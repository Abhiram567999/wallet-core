import CryptoKit
import Foundation
import LocalAuthentication
import WalletCore
import WalletCoreSwiftProtobuf

/// All wallet operations. Secrets are only decrypted inside `withSecrets`
/// and never returned to JavaScript except by `revealSecret`.
final class WalletStore {
  static let shared = WalletStore()
  private let lock = NSLock()
  private let main = KeychainStore.main
  private let recovery = KeychainStore.recovery
  private static let installedFlag = "app.foxsafe.installed"
  static let minPasscodeLength = 6
  static let defaultCoins: [UInt32] = [0, 60, 195, 501] // Bitcoin, Ethereum, TRON, Solana
  /// Chains whose addresses go into the recovery address index (SPEC §5). EVM networks share Ethereum's address.
  static let indexCoins: [UInt32] = [0, 2, 3, 60, 118, 144, 145, 148, 195, 354, 397, 501, 607, 637, 784, 1815, 20000714]
  /// Accounts whose addresses go into the recovery address index (it must stay small).
  static let indexAccounts = 5
  /// Most accounts one import may create at once.
  static let maxImportAccounts = 500
  static let solanaPaths = ["phantom", "trust"]

  // MARK: Models

  struct Info: Codable {
    var id: String
    var name: String
    var kind: String // single | multi | hd
    var secretType: String // mnemonic | privateKey
    var coins: [UInt32]
    var createdAt: String
    var backup: Backup
    var accounts: [Account]
    /// Phrase wallets: "phantom" or "trust" (SPEC §2.2); nil in wallets saved before it existed means "trust".
    var solanaPath: String?
    struct Backup: Codable { var manual: Bool; var cloud: Bool }
    /// HD account: index on the phrase (SPEC §2.1) and a display name.
    struct Account: Codable, Equatable { var index: UInt32; var name: String }

    var dict: [String: Any] {
      var out: [String: Any] = ["id": id, "name": name, "kind": kind, "secretType": secretType, "coins": coins, "createdAt": createdAt,
                                "backup": ["manual": backup.manual, "cloud": backup.cloud],
                                "accounts": accounts.map { ["index": $0.index, "name": $0.name] }]
      if secretType == "mnemonic" { out["solanaPath"] = solanaPath ?? "trust" }
      return out
    }
  }

  /// What the main copy stores per wallet. Only `envelope` holds the secret,
  /// encrypted with a data key that only the wrapping key can unlock.
  struct Stored: Codable {
    var info: Info
    var addresses: [String: [String: String]] // account index -> CoinType raw value -> address (public)
    var wrappedKey: String
    var envelope: String
  }

  /// A wallet with its secret, as inside an envelope (SPEC §4 plaintext).
  struct Record {
    var id: String
    var name: String
    var kind: String
    var coins: [UInt32]
    var createdAt: String
    var words: String?
    var passphrase: String?
    var keyHex: String?
    var keyCoin: UInt32?
    var accounts: [Info.Account] = [.init(index: 0, name: "Account 1")]
    var solanaPath = "trust"

    var json: [String: Any] {
      var secret: [String: Any]
      if let words {
        secret = ["type": "mnemonic", "words": words]
        if let passphrase, !passphrase.isEmpty { secret["passphrase"] = passphrase }
      } else {
        secret = ["type": "privateKey", "hex": keyHex!, "coin": keyCoin!]
      }
      var out: [String: Any] = ["id": id, "name": name, "kind": kind, "coins": coins, "createdAt": createdAt, "secret": secret]
      if words != nil {
        out["accounts"] = accounts.map { ["index": $0.index, "name": $0.name] }
        out["solanaPath"] = solanaPath
      }
      return out
    }
  }

  // MARK: Payload encoding (mirrors src/vault.ts)

  static func encodeVault(_ records: [Record]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["v": 1, "wallets": records.map(\.json)], options: [.sortedKeys])
  }

  static func decodeVault(_ data: Data) throws -> [Record] {
    guard let p = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          (p["v"] as? NSNumber)?.intValue == 1, let wallets = p["wallets"] as? [[String: Any]]
    else { throw WalletError.invalid("unsupported vault data") }
    return try wallets.enumerated().map { i, w in
      func bad(_ what: String) -> WalletError { .invalid("wallet \(i): \(what)") }
      guard let id = w["id"] as? String, !id.isEmpty else { throw bad("id") }
      guard let name = w["name"] as? String else { throw bad("name") }
      guard let kind = w["kind"] as? String, ["multi", "single", "hd"].contains(kind) else { throw bad("kind") }
      guard let coins = (w["coins"] as? [NSNumber])?.map(\.uint32Value) else { throw bad("coins") }
      guard let createdAt = w["createdAt"] as? String else { throw bad("createdAt") }
      guard let s = w["secret"] as? [String: Any] else { throw bad("secret") }
      var r = Record(id: id, name: name, kind: kind, coins: coins, createdAt: createdAt)
      switch s["type"] as? String {
      case "mnemonic":
        guard let words = s["words"] as? String, [12, 15, 18, 21, 24].contains(words.split(separator: " ").count) else { throw bad("mnemonic") }
        r.words = words
        r.passphrase = s["passphrase"] as? String
      case "privateKey":
        guard let hex = s["hex"] as? String, hex.count == 64, Data(hexString: hex) != nil else { throw bad("private key") }
        guard let coin = (s["coin"] as? NSNumber)?.uint32Value else { throw bad("private key coin") }
        guard kind == "single" else { throw bad("a private-key wallet must be single-chain") }
        r.keyHex = hex
        r.keyCoin = coin
      default:
        throw bad("unknown secret type")
      }
      if r.keyHex != nil, coins.count != 1 { throw bad("a private-key wallet has exactly one coin") }
      if coins.isEmpty { throw bad("coins") }
      if let list = w["accounts"] {
        guard r.words != nil, let arr = list as? [[String: Any]], !arr.isEmpty else { throw bad("accounts") }
        r.accounts = try arr.map { a in
          guard let n = a["index"] as? NSNumber, n.int64Value >= 0, n.int64Value <= 0x7fff_ffff, let name = a["name"] as? String
          else { throw bad("account") }
          return .init(index: n.uint32Value, name: name)
        }
        guard Set(r.accounts.map(\.index)).count == r.accounts.count else { throw bad("duplicate account") }
      }
      if let sp = w["solanaPath"] {
        guard r.words != nil, let sp = sp as? String, solanaPaths.contains(sp) else { throw bad("solanaPath") }
        r.solanaPath = sp
      }
      return r
    }
  }

  // MARK: First launch

  /// Keychain items outlive the app. On the first launch after an install the
  /// old main copy is removed, so only the passcode-locked recovery copy can
  /// bring wallets back (SPEC §3.2).
  func prepareFirstLaunch() {
    lock.lock(); defer { lock.unlock() }
    guard !UserDefaults.standard.bool(forKey: Self.installedFlag) else { return }
    try? main.deleteAll()
    try? WrappingKey.delete()
    UserDefaults.standard.set(true, forKey: Self.installedFlag)
  }

  // MARK: Passcode

  private struct Verifier: Codable { var v: Int; var salt: String; var m: Int; var t: Int; var hash: String }
  private struct RecoveryMeta: Codable { var v: Int; var salt: String; var m: Int; var t: Int }

  func hasPasscode() throws -> Bool { lock.lock(); defer { lock.unlock() }; return try main.get("passcode") != nil }

  func setPasscode(_ passcode: String) throws {
    lock.lock(); defer { lock.unlock() }
    guard try main.get("passcode") == nil else { throw WalletError.passcode("a passcode is already set; use changePasscode") }
    try writePasscode(passcode, recoverySalt: nil)
  }

  private func writePasscode(_ passcode: String, recoverySalt: (salt: String, m: Int, t: Int)?) throws {
    guard passcode.count >= Self.minPasscodeLength else { throw WalletError.passcode("at least \(Self.minPasscodeLength) characters") }
    let (m, t) = Envelope.defaultArgon2
    let salt = Envelope.random(16)
    let hash = try Envelope.argon2id(passcode, salt: salt, m: m, t: t)
    let v = Verifier(v: 1, salt: salt.base64EncodedString(), m: m, t: t, hash: hash.withUnsafeBytes { Data($0) }.base64EncodedString())
    try main.set(String(decoding: try JSONEncoder().encode(v), as: UTF8.self), for: "passcode")
    let meta = recoverySalt.map { RecoveryMeta(v: 1, salt: $0.salt, m: $0.m, t: $0.t) }
      ?? RecoveryMeta(v: 1, salt: Envelope.random(16).base64EncodedString(), m: m, t: t)
    try recovery.set(String(decoding: try JSONEncoder().encode(meta), as: UTF8.self), for: "meta")
  }

  private func checkPasscode(_ passcode: String) throws -> Bool {
    guard let raw = try main.get("passcode"),
          let v = try? JSONDecoder().decode(Verifier.self, from: Data(raw.utf8)) else { throw WalletError.passcode("no passcode set") }
    try PasscodeTries.checkAllowed(recovery)
    let hash = try Envelope.argon2id(passcode, salt: Data(base64Encoded: v.salt)!, m: v.m, t: v.t)
    let expected = Data(base64Encoded: v.hash)!
    // Constant-time comparison.
    let ok = hash.withUnsafeBytes { a in
      a.count == expected.count && zip(a, expected).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
    PasscodeTries.record(recovery, ok: ok)
    return ok
  }

  /// Wrong-passcode limit, kept below the app so a changed app can't skip it (security audit 15 Nov 2026).
  /// The first 5 wrong tries are free; then each further wrong try locks passcode checks for 1, 5, 15, then
  /// 60 minutes. A right passcode clears the count. It lives next to the recovery copy, so deleting and
  /// reinstalling the app doesn't reset it. Nothing is ever erased by wrong tries.
  enum PasscodeTries {
    static let account = "tries"
    static let free = 5
    static let waitsMinutes: [Double] = [1, 5, 15, 60]
    private struct State: Codable { var n: Int; var at: Double }

    private static func read(_ store: KeychainStore) -> State? {
      guard let raw = try? store.get(account) else { return nil }
      return try? JSONDecoder().decode(State.self, from: Data(raw.utf8))
    }

    /// Seconds still to wait after `n` wrong tries, the last at `at` (unix seconds).
    static func waitLeft(n: Int, at: Double, now: Double) -> Double {
      guard n >= free else { return 0 }
      let wait = waitsMinutes[min(n - free, waitsMinutes.count - 1)] * 60
      // A clock moved backwards doesn't shorten the wait.
      return max(0, wait - max(0, now - at))
    }

    static func checkAllowed(_ store: KeychainStore) throws {
      guard let s = read(store) else { return }
      let left = waitLeft(n: s.n, at: s.at, now: Date().timeIntervalSince1970)
      if left > 0 { throw WalletError.passcode("too many wrong tries; try again in \(Int((left / 60).rounded(.up))) min") }
    }

    static func record(_ store: KeychainStore, ok: Bool) {
      if ok { try? store.delete(account); return }
      let s = State(n: (read(store)?.n ?? 0) + 1, at: Date().timeIntervalSince1970)
      if let data = try? JSONEncoder().encode(s) { try? store.set(String(decoding: data, as: UTF8.self), for: account) }
    }
  }

  private func requirePasscode(_ passcode: String) throws {
    guard try checkPasscode(passcode) else { throw WalletError.passcode("wrong passcode") }
  }

  func verifyPasscode(_ passcode: String) throws -> Bool {
    lock.lock(); defer { lock.unlock() }
    return try checkPasscode(passcode)
  }

  func changePasscode(old: String, new: String) throws {
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(old)
    let cache = KeyCache()
    let entries = try recovery.accounts(prefix: "w.").map { ($0, try recovery.get($0)!) }
    let records = try entries.map { try Self.decodeVault(Envelope.open($0.1, .passcode(old), expect: .recovery, cache: cache)) }
    var backupKey = try backupSetting().map { try Envelope.open($0.key, .passcode(old), expect: .recovery, cache: cache) }
    defer { if let n = backupKey?.count { backupKey?.resetBytes(in: 0..<n) } }
    try writePasscode(new, recoverySalt: nil)
    let meta = try recoveryMeta()
    if let key = backupKey, var b = try backupSetting() {
      b.key = try Envelope.seal(.recovery, key, .passcode(new), salt: Data(base64Encoded: meta.salt)!, argon2: (meta.m, meta.t), cache: cache)
      try main.set(String(decoding: try JSONEncoder().encode(b), as: UTF8.self), for: "backup")
    }
    for (account, recs) in zip(entries.map(\.0), records) {
      let env = try Envelope.seal(.recovery, Self.encodeVault(recs), .passcode(new),
                                  salt: Data(base64Encoded: meta.salt)!, argon2: (meta.m, meta.t), cache: cache)
      try recovery.set(env, for: account)
    }
  }

  private func recoveryMeta() throws -> RecoveryMeta {
    guard let raw = try recovery.get("meta"), let m = try? JSONDecoder().decode(RecoveryMeta.self, from: Data(raw.utf8))
    else { throw WalletError.passcode("no passcode set") }
    return m
  }

  // MARK: Creating and importing

  func createWallet(name: String, kind: String, coin: UInt32?, wordCount: Int, coins: [UInt32]?, passcode: String) throws -> [String: Any] {
    guard wordCount == 12 || wordCount == 24 else { throw WalletError.invalid("wordCount must be 12 or 24") }
    // Entropy comes from the operating system's secure random generator
    // (SecRandomCopyBytes), never from the library's own generator.
    var entropy = Envelope.random(wordCount == 12 ? 16 : 32)
    defer { entropy.resetBytes(in: 0..<entropy.count) }
    guard let hd = HDWallet(entropy: entropy, passphrase: "") else { throw WalletError.crypto("could not generate a phrase") }
    return try addMnemonic(name: name, words: hd.mnemonic, passphrase: nil, kind: kind, coin: coin, coins: coins,
                           solanaPath: "phantom", accountCount: 1, passcode: passcode)
  }

  /// `accountCount` > 1 (hd only) brings back accounts 0 … n-1 at once, e.g. the ones the app found on the networks.
  func importMnemonic(name: String, words: String, passphrase: String?, kind: String, coin: UInt32?, coins: [UInt32]?,
                      solanaPath: String, accountCount: Int, passcode: String) throws -> [String: Any] {
    let normalized = words.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard Mnemonic.isValid(mnemonic: normalized) else { throw WalletError.invalid("this secret phrase is not valid") }
    return try addMnemonic(name: name, words: normalized, passphrase: passphrase, kind: kind, coin: coin, coins: coins,
                           solanaPath: solanaPath, accountCount: accountCount, passcode: passcode)
  }

  private func addMnemonic(name: String, words: String, passphrase: String?, kind: String, coin: UInt32?, coins: [UInt32]?,
                           solanaPath: String, accountCount: Int, passcode: String) throws -> [String: Any] {
    guard Self.solanaPaths.contains(solanaPath) else { throw WalletError.invalid("solanaPath must be phantom or trust") }
    guard accountCount >= 1, accountCount <= Self.maxImportAccounts else { throw WalletError.invalid("bad number of accounts") }
    guard accountCount == 1 || kind == "hd" else { throw WalletError.invalid("only HD wallets have more accounts") }
    let walletCoins: [UInt32]
    switch kind {
    case "multi", "hd": walletCoins = coins ?? Self.defaultCoins
    case "single":
      guard let coin, CoinType(rawValue: coin) != nil else { throw WalletError.invalid("a single-chain wallet needs a supported coin") }
      walletCoins = [coin]
    default: throw WalletError.invalid("kind must be single, multi or hd")
    }
    var record = Record(id: UUID().uuidString.lowercased(), name: name, kind: kind, coins: walletCoins,
                        createdAt: ISO8601DateFormatter().string(from: Date()), words: words, passphrase: passphrase)
    record.solanaPath = solanaPath
    record.accounts = (0..<accountCount).map { .init(index: UInt32($0), name: "Account \($0 + 1)") }
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(passcode)
    return try store(record, passcode: passcode).info.dict
  }

  func importPrivateKey(name: String, privateKey: String, coin: UInt32, passcode: String) throws -> [String: Any] {
    guard let coinType = CoinType(rawValue: coin) else { throw WalletError.invalid("unsupported coin") }
    var data = try Self.parsePrivateKey(privateKey, coinType)
    defer { data.resetBytes(in: 0..<data.count) }
    guard PrivateKey.isValid(data: data, curve: coinType.curve) else {
      throw WalletError.invalid("this private key is not valid for the chosen network")
    }
    let hex = data.hexString
    let record = Record(id: UUID().uuidString.lowercased(), name: name, kind: "single", coins: [coin],
                        createdAt: ISO8601DateFormatter().string(from: Date()), keyHex: hex, keyCoin: coin)
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(passcode)
    return try store(record, passcode: passcode).info.dict
  }

  /// Hex (with or without 0x). For Solana also base58 of the 64-byte secret
  /// key (private + public, as Phantom and Solflare export it) or of the
  /// 32-byte key, and the Solana CLI's JSON array (SPEC §2.2).
  static func parsePrivateKey(_ input: String, _ coin: CoinType) throws -> Data {
    let bad = WalletError.invalid("this private key is not valid for the chosen network")
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    var hex = text.lowercased()
    if hex.hasPrefix("0x") { hex.removeFirst(2) }
    if hex.count == 64, let d = Data(hexString: hex) { return d }
    guard coin == .solana else { throw bad }
    var raw: Data
    if text.hasPrefix("[") {
      guard let arr = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [NSNumber],
            arr.allSatisfy({ (0...255).contains($0.intValue) }) else { throw bad }
      raw = Data(arr.map { UInt8($0.intValue) })
    } else {
      guard let d = Base58.decodeNoCheck(string: text) else { throw bad }
      raw = d
    }
    defer { raw.resetBytes(in: 0..<raw.count) }
    switch raw.count {
    case 32: return Data(raw)
    case 64:
      let secret = Data(raw.prefix(32))
      guard let key = PrivateKey(data: secret), key.getPublicKeyEd25519().data == raw.suffix(32) else {
        throw WalletError.invalid("this Solana key doesn't match its own public key")
      }
      return secret
    default: throw bad
    }
  }

  /// Writes the main copy and the recovery entry for one wallet.
  /// Caller holds the lock and has checked the passcode.
  @discardableResult
  /// `previous` addresses (same secret and Solana path) are reused, so adding an account only derives that account.
  private func store(_ r: Record, passcode: String?, cache: KeyCache? = nil, writeRecovery: Bool = true, keep: Info? = nil,
                     previous: [String: [String: String]] = [:]) throws -> Stored {
    let addresses = try Self.deriveAddresses(r, coins: keep?.coins ?? r.coins, previous: previous)
    var dataKey = Envelope.random(32)
    defer { dataKey.resetBytes(in: 0..<dataKey.count) }
    let envelope = try Envelope.seal(.device, Self.encodeVault([r]), .key(dataKey))
    let wrapped = try WrappingKey.wrap(dataKey)
    let info = Info(id: r.id, name: keep?.name ?? r.name, kind: r.kind, secretType: r.words != nil ? "mnemonic" : "privateKey",
                    coins: keep?.coins ?? r.coins, createdAt: r.createdAt, backup: keep?.backup ?? .init(manual: false, cloud: false),
                    accounts: r.accounts, solanaPath: r.words != nil ? r.solanaPath : nil)
    let stored = Stored(info: info, addresses: addresses, wrappedKey: wrapped.base64EncodedString(), envelope: envelope)
    if writeRecovery, let passcode {
      let meta = try recoveryMeta()
      let entry = try Envelope.seal(.recovery, Self.encodeVault([r]), .passcode(passcode),
                                    salt: Data(base64Encoded: meta.salt)!, argon2: (meta.m, meta.t), cache: cache)
      try recovery.set(entry, for: "w.\(r.id)")
      let indexed = r.accounts.map(\.index).sorted().prefix(Self.indexAccounts)
      let remembered = indexed.flatMap { i in Self.indexCoins.compactMap { addresses[String(i)]?[String($0)] } }
      try recovery.set(AddressIndex.build(remembered), for: "i.\(r.id)")
    }
    try save(stored)
    writeLabel(info)
    return stored
  }

  /// What a wallet looks like (name, account names, networks, backup state) next to its recovery copy,
  /// so a restore brings back the names the user chose. No secrets: plain JSON in the device-only keychain.
  private struct Label: Codable { var name: String; var accounts: [Info.Account]; var coins: [UInt32]; var backup: Info.Backup }

  private func writeLabel(_ info: Info) {
    let label = Label(name: info.name, accounts: info.accounts, coins: info.coins, backup: info.backup)
    if let data = try? JSONEncoder().encode(label) { try? recovery.set(String(decoding: data, as: UTF8.self), for: "l.\(info.id)") }
  }

  private func readLabel(_ id: String) -> Label? {
    guard let raw = try? recovery.get("l.\(id)") else { return nil }
    return try? JSONDecoder().decode(Label.self, from: Data(raw.utf8))
  }

  private func save(_ s: Stored) throws {
    try main.set(String(decoding: try JSONEncoder().encode(s), as: UTF8.self), for: "w.\(s.info.id)")
  }

  private func load(_ id: String) throws -> Stored {
    guard let raw = try main.get("w.\(id)") else { throw WalletError.notFound("no wallet \(id)") }
    return try JSONDecoder().decode(Stored.self, from: Data(raw.utf8))
  }

  // MARK: Addresses

  /// Public addresses, derived once while the secret is at hand. Account 0
  /// gets every chain, so more chains can be switched on without the secret;
  /// other accounts get the wallet's chains and the recovery-index chains
  /// (every chain for 100 accounts would be ~1 MB and seconds of work).
  static func deriveAddresses(_ r: Record, coins: [UInt32], previous: [String: [String: String]] = [:]) throws -> [String: [String: String]] {
    var out: [String: [String: String]] = [:]
    if let words = r.words {
      var wallet: HDWallet?
      let others = Set(coins + indexCoins).compactMap { CoinType(rawValue: $0) }
      for account in r.accounts {
        var byCoin = previous[String(account.index)] ?? [:]
        for coin in account.index == 0 ? CoinType.allCases : others where byCoin[String(coin.rawValue)] == nil {
          if wallet == nil {
            guard let hd = HDWallet(mnemonic: words, passphrase: r.passphrase ?? "") else { throw WalletError.invalid("bad phrase") }
            wallet = hd
          }
          byCoin[String(coin.rawValue)] = try address(wallet!, coin, account.index, r.solanaPath)
        }
        out[String(account.index)] = byCoin
      }
    } else if let hex = r.keyHex, let raw = r.keyCoin, let coin = CoinType(rawValue: raw), let key = PrivateKey(data: Data(hexString: hex)!) {
      // One secp256k1 key gives the same address on every EVM network.
      let coins = coin.blockchain == .ethereum ? CoinType.allCases.filter { $0.blockchain == .ethereum } : [coin]
      out["0"] = Dictionary(uniqueKeysWithValues: coins.map { (String($0.rawValue), $0.deriveAddress(privateKey: key)) })
    }
    return out
  }

  // MARK: HD accounts (SPEC §2.1, mirrors src/hd.ts)

  static func blockchainName(_ coin: CoinType) -> String {
    switch coin.blockchain {
    case .ethereum: return "ethereum"
    case .tron: return "tron"
    case .cosmos: return "cosmos"
    default: return "other"
    }
  }

  static func basePath(_ coin: CoinType, _ solanaPath: String) -> String {
    coin == .solana && solanaPath == "phantom" ? "m/44'/501'/0'/0'" : coin.derivationPath()
  }

  static func accountPath(_ coin: CoinType, _ index: UInt32, _ solanaPath: String) throws -> String {
    let base = basePath(coin, solanaPath)
    guard index > 0 else { return base }
    guard index <= 0x7fff_ffff else { throw WalletError.invalid("bad account index") }
    var parts = base.split(separator: "/").map(String.init)
    guard parts.first == "m", parts.count >= 4 else { throw WalletError.crypto("unexpected path \(base)") }
    if ["ethereum", "tron", "cosmos"].contains(blockchainName(coin)) || parts[3] != "0'" {
      parts[parts.count - 1] = parts[parts.count - 1].hasSuffix("'") ? "\(index)'" : "\(index)"
    } else {
      parts[3] = "\(index)'"
    }
    return parts.joined(separator: "/")
  }

  /// True when account 0 is the library's default path, which has a faster call.
  private static func isDefault(_ coin: CoinType, _ index: UInt32, _ solanaPath: String) -> Bool {
    index == 0 && !(coin == .solana && solanaPath == "phantom")
  }

  static func key(_ hd: HDWallet, _ coin: CoinType, _ index: UInt32, _ solanaPath: String) throws -> PrivateKey {
    if isDefault(coin, index, solanaPath), let k = hd.getKeyForCoin(coin: coin) { return k }
    guard let k = hd.getKey(coin: coin, derivationPath: try accountPath(coin, index, solanaPath)) else { throw WalletError.crypto("could not derive the key") }
    return k
  }

  static func address(_ hd: HDWallet, _ coin: CoinType, _ index: UInt32, _ solanaPath: String) throws -> String {
    if isDefault(coin, index, solanaPath) {
      guard let a = hd.getAddressForCoin(coin: coin) else { throw WalletError.crypto("could not derive an address") }
      return a
    }
    return coin.deriveAddress(privateKey: try key(hd, coin, index, solanaPath))
  }

  func list() throws -> [[String: Any]] {
    lock.lock(); defer { lock.unlock() }
    return try main.accounts(prefix: "w.").map { try load(String($0.dropFirst(2))).info }
      .sorted { $0.createdAt < $1.createdAt }.map(\.dict)
  }

  func addresses(id: String, coins: [UInt32], account: UInt32) throws -> [[String: Any]] {
    lock.lock(); defer { lock.unlock() }
    let s = try load(id)
    guard let byCoin = s.addresses[String(account)] else { throw WalletError.notFound("no account \(account)") }
    return try coins.compactMap { c in
      guard let a = byCoin[String(c)], let coin = CoinType(rawValue: c) else { return nil }
      return ["coin": c, "address": a, "derivationPath": s.info.secretType == "mnemonic" ? try Self.accountPath(coin, account, s.info.solanaPath ?? "trust") : ""]
    }
  }

  /// Adds the next HD account. Needs the secret (Face ID) to derive its
  /// addresses and the passcode to update the recovery copy.
  func addAccount(id: String, name: String?, passcode: String) throws -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(passcode)
    let s = try load(id)
    guard s.info.kind == "hd" else { throw WalletError.invalid("only HD wallets have more accounts; create a new wallet instead") }
    return try withSecrets([id], reason: "Add an account") { records in
      var r = Self.withCurrentNames(records[0], s.info)
      let next = (r.accounts.map(\.index).max() ?? 0) + 1
      r.accounts.append(.init(index: next, name: name ?? "Account \(next + 1)"))
      return try store(r, passcode: passcode, keep: s.info, previous: s.addresses).info.dict
    }
  }

  func removeAccount(id: String, index: UInt32, passcode: String) throws -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(passcode)
    guard index != 0 else { throw WalletError.invalid("the first account can't be removed") }
    let s = try load(id)
    return try withSecrets([id], reason: "Remove an account") { records in
      var r = Self.withCurrentNames(records[0], s.info)
      guard r.accounts.contains(where: { $0.index == index }) else { throw WalletError.notFound("no account \(index)") }
      r.accounts.removeAll { $0.index == index }
      return try store(r, passcode: passcode, keep: s.info, previous: s.addresses).info.dict
    }
  }

  /// Account names live in the public info (renames don't need the secret); carry them into the sealed record.
  static func withCurrentNames(_ r: Record, _ info: Info) -> Record {
    var out = r
    let names = Dictionary(info.accounts.map { ($0.index, $0.name) }, uniquingKeysWith: { a, _ in a })
    out.accounts = r.accounts.map { .init(index: $0.index, name: names[$0.index] ?? $0.name) }
    return out
  }

  func renameAccount(id: String, index: UInt32, name: String) throws -> [String: Any] {
    try update(id: id) { info in
      guard let i = info.accounts.firstIndex(where: { $0.index == index }) else { throw WalletError.notFound("no account \(index)") }
      info.accounts[i].name = name
    }
  }

  func update(id: String, _ change: (inout Info) throws -> Void) throws -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    var s = try load(id)
    try change(&s.info)
    try save(s)
    writeLabel(s.info)
    return s.info.dict
  }

  /// Changes the chains shown. If an account lacks an address for a new chain,
  /// it is derived now, which needs the secret (Face ID).
  func setCoins(id: String, coins: [UInt32]) throws -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    var s = try load(id)
    guard s.info.secretType == "mnemonic" else { throw WalletError.invalid("a private-key wallet keeps its one network") }
    guard !coins.isEmpty, coins.allSatisfy({ CoinType(rawValue: $0) != nil }) else { throw WalletError.invalid("unsupported coin") }
    s.info.coins = coins
    if s.addresses.values.contains(where: { byCoin in coins.contains { byCoin[String($0)] == nil } }) {
      s.addresses = try withSecrets([id], reason: "Add the network") { records in
        try Self.deriveAddresses(Self.withCurrentNames(records[0], s.info), coins: coins, previous: s.addresses)
      }
    }
    try save(s)
    return s.info.dict
  }

  /// Switches how Solana addresses are derived (SPEC §2.2). The Solana
  /// addresses of every account change; the other chains stay the same.
  func setSolanaPath(id: String, solanaPath: String, passcode: String) throws -> [String: Any] {
    guard Self.solanaPaths.contains(solanaPath) else { throw WalletError.invalid("solanaPath must be phantom or trust") }
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(passcode)
    let s = try load(id)
    guard s.info.secretType == "mnemonic" else { throw WalletError.invalid("only phrase wallets have a Solana path") }
    return try withSecrets([id], reason: "Change the Solana address") { records in
      var r = Self.withCurrentNames(records[0], s.info)
      r.solanaPath = solanaPath
      let solana = String(CoinType.solana.rawValue)
      let kept = s.addresses.mapValues { $0.filter { $0.key != solana } }
      return try store(r, passcode: passcode, keep: s.info, previous: kept).info.dict
    }
  }

  /// Removes a wallet after Face ID / Touch ID: opening the wallet's own key (the same check as
  /// sending) proves it's the owner. Deletes the main copy and the recovery copy for good.
  func deleteWithBiometrics(id: String, reason: String) throws {
    lock.lock(); defer { lock.unlock() }
    _ = try load(id)
    _ = try withSecrets([id], reason: reason) { _ in true }
    try main.delete("w.\(id)")
    try recovery.delete("w.\(id)")
    try recovery.delete("i.\(id)")
    try? recovery.delete("l.\(id)")
  }

  func delete(id: String, passcode: String) throws {
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(passcode)
    _ = try load(id)
    try main.delete("w.\(id)")
    try recovery.delete("w.\(id)")
    try recovery.delete("i.\(id)")
    try? recovery.delete("l.\(id)")
  }

  // MARK: Using secrets

  /// Decrypts the given wallets for the length of `body`. On a real iPhone the
  /// Secure Enclave asks for Face ID / Touch ID / the device passcode once.
  private func withSecrets<T>(_ ids: [String], reason: String, _ body: ([Record]) throws -> T) throws -> T {
    let context = LAContext()
    context.localizedReason = reason
    defer { context.invalidate() }
    let records = try ids.map { id -> Record in
      let s = try load(id)
      var dataKey = try WrappingKey.unwrap(Data(base64Encoded: s.wrappedKey)!, context: context)
      defer { dataKey.resetBytes(in: 0..<dataKey.count) }
      guard let r = try Self.decodeVault(Envelope.open(s.envelope, .key(dataKey), expect: .device)).first, r.id == id else {
        throw WalletError.crypto("stored wallet does not match its id")
      }
      return r
    }
    return try body(records)
  }

  private static func privateKey(_ r: Record, coin: CoinType, account: UInt32) throws -> PrivateKey {
    if let words = r.words {
      guard r.accounts.contains(where: { $0.index == account }) else { throw WalletError.notFound("no account \(account)") }
      guard let hd = HDWallet(mnemonic: words, passphrase: r.passphrase ?? "") else { throw WalletError.crypto("could not derive the key") }
      return try key(hd, coin, account, r.solanaPath)
    }
    guard account == 0 else { throw WalletError.notFound("no account \(account)") }
    guard let hex = r.keyHex, let raw = r.keyCoin, let own = CoinType(rawValue: raw),
          own == coin || (own.blockchain == .ethereum && coin.blockchain == .ethereum),
          let key = PrivateKey(data: Data(hexString: hex)!) else { throw WalletError.invalid("this wallet is not for that network") }
    return key
  }

  /// Signs a Trust Wallet Core SigningInput built without a key:
  /// pre-image hash, sign inside this process, compile (SPEC §6).
  func signTransaction(id: String, coin raw: UInt32, inputBase64: String, account: UInt32, hint: String? = nil) throws -> String {
    try signTransactions(id: id, coin: raw, inputsBase64: [inputBase64], account: account, hint: hint)[0]
  }

  // MARK: Secure send screen (SPEC §7.13)

  /// `hint` JSON from the app: {lang?, to?}. Only the language and a Solana owner address (checked) are taken from it.
  static func sendHint(_ json: String?) -> (lang: String, to: String?) {
    guard let json, let h = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return ("en", nil) }
    let lang = (h["lang"] as? String).flatMap { SendScreenText.all[$0] != nil ? $0 : nil } ?? "en"
    return (lang, h["to"] as? String)
  }

  /// The button colour named in the hint ({color: id}), looked up in the native list; nil = ink.
  static func sendHintColour(_ json: String?) -> String? {
    guard let json, let h = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], let id = h["color"] as? String else { return nil }
    return SendSummary.buttonColours[id]
  }

  /// Every public address of every wallet on this phone (for "your own address"). Caller holds the lock.
  private func ownAddresses() -> Set<String> {
    var out = Set<String>()
    for account in (try? main.accounts(prefix: "w.")) ?? [] {
      guard let s = try? load(String(account.dropFirst(2))) else { continue }
      for byCoin in s.addresses.values { for a in byCoin.values { out.insert(a.hasPrefix("0x") ? a.lowercased() : a) } }
    }
    return out
  }

  /// Shows the secure send screen and throws if the user cancels. Caller holds the lock; runs before Face ID.
  private func confirmSend(_ summary: SendSummary, lang: String, site: String? = nil, feeIsToken: Bool = false, hint: String? = nil) throws {
    let to = summary.to.hasPrefix("0x") ? summary.to.lowercased() : summary.to
    let own = !to.isEmpty && ownAddresses().contains(to)
    var screen = summary.screen(lang: lang, own: own, site: site, feeIsToken: feeIsToken)
    screen.markHex = Self.sendHintColour(hint)
    guard try SecureSendScreen.confirm(screen) else {
      throw WalletError.invalid("send cancelled")
    }
  }

  /// A transaction plus Foxsafe's network-fee extras with one Face ID (gasless).
  /// The batch rule is enforced here, below the app (SPEC §7.2). After the first
  /// transaction, each extra one must be either
  ///   - THE fee transfer: at most 5 USDT to Foxsafe's fee wallet (at most one), or
  ///   - an energy payment: plain TRX, at most 0.5 TRX, to an energy seller (at most two;
  ///     Foxsafe tops the wallet up with that TRX first, founder 14 Nov 2026),
  /// all from this wallet. So even a tampered app can't use one Face ID to pay
  /// anyone else more than 2 × 0.5 TRX.
  func signTransactions(id: String, coin raw: UInt32, inputsBase64: [String], account: UInt32, hint: String? = nil) throws -> [String] {
    lock.lock(); defer { lock.unlock() }
    guard let coin = CoinType(rawValue: raw), (1...4).contains(inputsBase64.count) else { throw WalletError.invalid("bad coin or inputs") }
    var inputs = try inputsBase64.map { b64 -> Data in
      guard let d = Data(base64Encoded: b64) else { throw WalletError.invalid("bad input") }
      return d
    }
    // A TRON input can carry a second transaction as raw JSON, which the signer would sign INSTEAD of
    // the `transaction` the rules below read. Every TRON input is rebuilt from its `transaction` only.
    if coin == .tron { inputs = try inputs.map { try Self.tronTransactionOnly($0) } }
    // Checked before Face ID, so a refused batch never asks.
    var owners: [String] = []
    var fees = 0, energy = 0
    for extra in inputs.dropFirst() {
      let (kind, owner) = try Self.gaslessExtraOwner(extra, coin: coin)
      if kind == .fee { fees += 1 } else { energy += 1 }
      owners.append(owner)
    }
    guard fees <= 1 else { throw WalletError.invalid("only one fee transfer is allowed") }
    guard energy <= 2 else { throw WalletError.invalid("at most two energy payments are allowed") }
    // What is really signed, on a screen the app can't draw or press (SPEC §7.13).
    let h = Self.sendHint(hint)
    try confirmSend(SendSummary.read(inputs, coin: coin, hintTo: h.to), lang: h.lang, hint: hint)
    return try withSecrets([id], reason: inputs.count > 1 ? "Confirm the transfer and its network fee" : "Confirm the transaction") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      let own = coin.deriveAddress(privateKey: key)
      if owners.contains(where: { $0 != own }) {
        throw WalletError.invalid("the network fee is not paid from this wallet")
      }
      return try inputs.map { try Self.signOne($0, key: key, coin: coin) }
    }
  }

  /// Foxsafe's fee wallets and the largest amounts one Face ID may pay. Changing
  /// them needs a new app build on purpose: an app update can't redirect fees.
  enum FeePolicy {
    static let tronUSDT = "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"
    static let tronFeeWallet = "TRmToStoTAxU414feHAS67w33Qzi4VyEVJ"
    /// Fees may go to the founder's hardware wallet or to the Vault (build 19 on, §7.10).
    static var tronFeeWallets: Set<String> { VaultPolicy.vault.isEmpty ? [tronFeeWallet] : [tronFeeWallet, VaultPolicy.vault] }
    static let maxFee: UInt64 = 5_000_000 // 5 USDT (6 decimals)
    static let maxEnergyPaymentSun: Int64 = 500_000 // 0.5 TRX
  }

  enum GaslessExtra { case fee, energy }

  /// A TRON SigningInput holding ONLY its `transaction`. Trust Wallet Core signs `raw_json` instead of
  /// `transaction` when both are present, so a rule that reads `transaction` could be shown a small decoy
  /// while something else is signed (security audit 15 Nov 2026). Raw JSON is refused; a key or any other
  /// extra field is dropped by rebuilding the input.
  static func tronTransactionOnly(_ data: Data) throws -> Data {
    let input = try TronSigningInput(serializedBytes: data)
    guard input.rawJson.isEmpty, input.hasTransaction else {
      throw WalletError.invalid("this TRON transaction is in a form Foxsafe does not sign")
    }
    var clean = TronSigningInput()
    clean.transaction = input.transaction
    return try clean.serializedData()
  }

  /// Returns what an extra gasless transaction is and its sender; throws if it is neither.
  static func gaslessExtraOwner(_ data: Data, coin: CoinType) throws -> (GaslessExtra, String) {
    guard coin == .tron else { throw WalletError.invalid("a second transaction is allowed only for TRON network fees") }
    let input = try TronSigningInput(serializedBytes: data)
    switch input.transaction.contractOneof {
    case .transferTrc20Contract(let t)?:
      guard t.contractAddress == FeePolicy.tronUSDT, FeePolicy.tronFeeWallets.contains(t.toAddress) else {
        throw WalletError.invalid("the fee transfer does not go to Foxsafe's fee wallet")
      }
      let digits = t.amount.drop(while: { $0 == 0 })
      guard digits.count <= 8 else { throw WalletError.invalid("the fee is too large") }
      let amount = digits.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
      guard amount > 0, amount <= FeePolicy.maxFee else { throw WalletError.invalid("the fee is above 5 USDT") }
      return (.fee, t.ownerAddress)
    case .transfer(let t)?:
      guard t.amount > 0, t.amount <= FeePolicy.maxEnergyPaymentSun else { throw WalletError.invalid("an energy payment is above 0.5 TRX") }
      guard input.transaction.memo.isEmpty else { throw WalletError.invalid("an energy payment can't carry a note") }
      return (.energy, t.ownerAddress)
    default:
      throw WalletError.invalid("the second transaction is not a fee transfer")
    }
  }

  // MARK: Vault payouts (SPEC §7.10)

  /// Foxsafe's Vault: a normal TRON account on the founder's phone that collects the network fees.
  /// The server only PREPARES refill rounds; this signs a round's payouts with ONE Face ID, and only
  /// for the Vault. Compiled in on purpose: an app update can't widen it.
  enum VaultPolicy {
    /// The Vault's TRON address. Empty = no Vault in this build (signVaultRound refuses everything).
    static let vault = "TR9dqsxAgkBpG5oDMA8FQmPjzfqNBErczM"
    /// USDT may only go here (the founder's hardware wallet: the round's profit).
    static let hardwareWallet = "TRmToStoTAxU414feHAS67w33Qzi4VyEVJ"
    static let maxInputs = 8
    /// Most TRX one round may pay, and most TRX the Vault may pay in one UTC day (founder, 16 Nov 2026).
    static let maxTrxPerRoundSun: Int64 = 1_000_000_000 // 1,000 TRX
    static let maxTrxPerDaySun: Int64 = 1_000_000_000 // 1,000 TRX
    /// The only addresses Vault TRX may go to (founder checked them, 16 Nov 2026). A new deposit address needs a new build.
    static let trxReceivers: Set<String> = [
      "TT2mzRS777y9518hxKfVL2DTuMG1BpUSqE", // Netts deposit
      "TJm8MZnZWJdV9ArThSBBtSmSktanSdhe79", // CatFee deposit
      "THeYpVaHfJkT99TbTskXqeEmi8AyiqYn2U", // TronSave deposit
      "TB7nNA9KGhXAsjreaGZmuasTdfYEZhx4Yw", // Foxsafe's top-up wallet (0.1 TRX route)
      // "Send 0.1 TRX, get energy" sellers (energy for the profit transfer), as in the app's energySellers.ts.
      "TXQ6ejLmJuptqNvRDTFuC8GFzamWeCscLb", "TW1MxjQSJdSFBEU5gwciN6668WfRUggQjv", "TKnrsgMVMg5eo4eXb7mCmcUzBsGBoukgiB",
      "TN6U9hEWe6xYRFwWCqubMh1GG8YdqvhiYH", "TRy4P7VtpXWeoekqqyJjGzavQeFA4h5XhL",
    ]
    /// TRX signed today: {day: "YYYY-MM-DD" (UTC), sun}. Kept beside the recovery copy, so a reinstall doesn't reset it.
    static let spentAccount = "vault.spent"

    static func today(_ now: Date = Date()) -> String {
      let f = DateFormatter()
      f.calendar = Calendar(identifier: .gregorian)
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = TimeZone(identifier: "UTC")
      f.dateFormat = "yyyy-MM-dd"
      return f.string(from: now)
    }
  }

  private struct VaultSpent: Codable { var day: String; var sun: Int64 }

  /// TRX the Vault has signed for today (UTC).
  private func vaultSpentToday() -> Int64 {
    guard let raw = try? recovery.get(VaultPolicy.spentAccount),
          let s = try? JSONDecoder().decode(VaultSpent.self, from: Data(raw.utf8)), s.day == VaultPolicy.today() else { return 0 }
    return max(0, s.sun)
  }

  /// Signs a Vault payout round: 1–8 TRON transactions from the Vault, each either plain TRX (any
  /// receiver: Netts, CatFee, TronSave, our top-up wallet, an energy seller; at most 3,000 TRX in
  /// all) or USDT to the founder's hardware wallet. No notes. Shape first, then the Vault check,
  /// both before Face ID; after it, the key must be the Vault's.
  func signVaultRound(id: String, coin raw: UInt32, inputsBase64: [String], account: UInt32) throws -> [String] {
    lock.lock(); defer { lock.unlock() }
    guard let coin = CoinType(rawValue: raw), coin == .tron, (1...VaultPolicy.maxInputs).contains(inputsBase64.count) else {
      throw WalletError.invalid("a vault round is 1 to 8 TRON transactions")
    }
    let inputs = try inputsBase64.map { b64 -> Data in
      guard let d = Data(base64Encoded: b64) else { throw WalletError.invalid("bad input") }
      return try Self.tronTransactionOnly(d) // what is checked below is exactly what is signed
    }
    var trx: Int64 = 0
    var owners = Set<String>()
    for d in inputs {
      let input = try TronSigningInput(serializedBytes: d)
      guard input.transaction.memo.isEmpty else { throw WalletError.invalid("a vault payout can't carry a note") }
      switch input.transaction.contractOneof {
      case .transfer(let t)?:
        guard t.amount > 0, t.amount <= VaultPolicy.maxTrxPerRoundSun else { throw WalletError.invalid("a vault round may send at most 1,000 TRX") }
        guard VaultPolicy.trxReceivers.contains(t.toAddress) else { throw WalletError.invalid("TRX from the vault may only go to an address on the Vault's list") }
        trx += t.amount
        owners.insert(t.ownerAddress)
      case .transferTrc20Contract(let t)?:
        guard t.contractAddress == FeePolicy.tronUSDT, t.toAddress == VaultPolicy.hardwareWallet else {
          throw WalletError.invalid("USDT from the vault may only go to the hardware wallet")
        }
        owners.insert(t.ownerAddress)
      default:
        throw WalletError.invalid("a vault payout may only send TRX, or USDT to the hardware wallet")
      }
    }
    guard trx <= VaultPolicy.maxTrxPerRoundSun else { throw WalletError.invalid("a vault round may send at most 1,000 TRX") }
    guard owners.count == 1, let owner = owners.first else { throw WalletError.invalid("every payout must come from the same wallet") }
    guard !VaultPolicy.vault.isEmpty, owner == VaultPolicy.vault else { throw WalletError.invalid("only the Vault can sign a payout round") }
    let spent = vaultSpentToday()
    guard spent + trx <= VaultPolicy.maxTrxPerDaySun else {
      throw WalletError.invalid("the vault may send at most 1,000 TRX a day (\((VaultPolicy.maxTrxPerDaySun - spent) / 1_000_000) TRX left today)")
    }
    return try withSecrets([id], reason: "Approve the Vault payouts") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      guard coin.deriveAddress(privateKey: key) == owner else { throw WalletError.invalid("this wallet is not the Vault") }
      let signed = try inputs.map { try Self.signOne($0, key: key, coin: coin) }
      // Counted when signed (even if it is never sent), so the limit can't be beaten by not reporting a send.
      let next = VaultSpent(day: VaultPolicy.today(), sun: vaultSpentToday() + trx)
      try recovery.set(String(decoding: try JSONEncoder().encode(next), as: UTF8.self), for: VaultPolicy.spentAccount)
      return signed
    }
  }

  // MARK: Cosmos family (THORChain, Cosmos Hub, Osmosis, Injective …)

  /// Signs a Cosmos SigningInput built without any key (src/tx.ts cosmosSendInput /
  /// thorchainDepositInput). Protobuf mode needs the signer's public key, which the app never
  /// has: it is added here after checking every message is sent by this wallet (SPEC §7.5).
  func signCosmos(id: String, coin raw: UInt32, inputBase64: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    guard let coin = CoinType(rawValue: raw), [Blockchain.cosmos, .thorchain, .nativeInjective].contains(coin.blockchain) else {
      throw WalletError.invalid("this network is not a Cosmos network")
    }
    guard let data = Data(base64Encoded: inputBase64), let input = try? CosmosSigningInput(serializedBytes: data) else {
      throw WalletError.invalid("bad input")
    }
    guard input.signingMode == .protobuf, input.publicKey.isEmpty, input.privateKey.isEmpty, !input.messages.isEmpty else {
      throw WalletError.invalid("not a Cosmos transaction this wallet can sign")
    }
    // Only plain sends and THORChain sends / deposits. Checked before Face ID.
    for m in input.messages {
      switch m.messageOneof {
      case .sendCoinsMessage?: continue
      case .thorchainSendMessage?, .thorchainDepositMessage?:
        guard coin.blockchain == .thorchain else { throw WalletError.invalid("this kind of Cosmos message is not supported") }
      default: throw WalletError.invalid("this kind of Cosmos message is not supported")
      }
    }
    return try withSecrets([id], reason: "Confirm the transaction") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      let own = coin.deriveAddress(privateKey: key)
      guard let ownData = AnyAddress(string: own, coin: coin)?.data else { throw WalletError.crypto("could not read the wallet address") }
      for m in input.messages {
        let fromWallet: Bool
        switch m.messageOneof {
        case .sendCoinsMessage(let send)?: fromWallet = send.fromAddress == own
        case .thorchainSendMessage(let send)?: fromWallet = send.fromAddress == ownData
        case .thorchainDepositMessage(let deposit)?: fromWallet = deposit.signer == ownData
        default: fromWallet = false
        }
        guard fromWallet else { throw WalletError.invalid("this transaction is not from this wallet") }
      }
      var signed = input
      signed.publicKey = key.getPublicKey(coinType: coin).data
      return try Self.signOne(try signed.serializedData(), key: key, coin: coin)
    }
  }

  // MARK: Network group 2 (XRP, Stellar, Polkadot, NEAR, TON, Aptos, Sui, Cardano)

  static let networkCoins: Set<CoinType> = [.xrp, .stellar, .polkadot, .near, .ton, .aptos, .sui, .cardano]

  /// A plain transfer on a group-2 network (and USDT-style jettons on TON). The
  /// shape is checked before Face ID; the sender is checked and the wallet's
  /// public key (and Cardano's change address) filled in here, below the app
  /// layer, so a changed app can't sign anything else with one prompt (SPEC §7).
  func signNetwork(id: String, coin raw: UInt32, inputBase64: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    guard let coin = CoinType(rawValue: raw), Self.networkCoins.contains(coin) else { throw WalletError.invalid("this network can't be signed here") }
    guard let data = Data(base64Encoded: inputBase64) else { throw WalletError.invalid("bad input") }
    _ = try Self.networkInput(data, coin: coin, own: nil, publicKey: nil)
    return try withSecrets([id], reason: "Confirm the transaction") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      let own = coin.deriveAddress(privateKey: key)
      let ready = try Self.networkInput(data, coin: coin, own: own, publicKey: key.getPublicKey(coinType: coin).data)
      return try Self.signOne(ready, key: key, coin: coin)
    }
  }

  /// Checks a group-2 input. With `own` (after Face ID) also checks the sender and
  /// returns the input completed with the wallet's public key, ready to sign.
  static func networkInput(_ data: Data, coin: CoinType, own: String?, publicKey: Data?) throws -> Data {
    let unsupported = WalletError.invalid("not a transfer this wallet can sign")
    let notOwn = WalletError.invalid("this transaction is not from this wallet")
    switch coin {
    case .xrp:
      var i = try RippleSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty, i.publicKey.isEmpty else { throw unsupported }
      if !i.rawJson.isEmpty {
        // Payments with a memo (THORChain swaps): XRP only, no flags, no other fields.
        guard i.operationOneof == nil, let json = i.rawJson.data(using: .utf8),
              let tx = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw unsupported }
        let allowed: Set<String> = ["TransactionType", "Account", "Destination", "Amount", "Fee", "Sequence", "LastLedgerSequence", "Flags", "Memos", "DestinationTag"]
        guard Set(tx.keys).isSubset(of: allowed), tx["TransactionType"] as? String == "Payment", tx["Amount"] is String,
              (tx["Flags"] as? Int ?? 0) == 0 else { throw unsupported }
        if let own, tx["Account"] as? String != own { throw notOwn }
        i.rawJson = try checkedJSON(tx) // sign the fields that were checked, not the app's text
      } else {
        guard case .opPayment(let pay)? = i.operationOneof, case .amount? = pay.amountOneof else { throw unsupported }
        if let own, i.account != own { throw notOwn }
      }
      guard let publicKey else { return data }
      i.publicKey = publicKey
      return try i.serializedData()
    case .stellar:
      let i = try StellarSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty else { throw unsupported }
      switch i.operationOneof {
      case .opCreateAccount?: break
      case .opPayment(let pay)?: guard !pay.hasAsset || (pay.asset.issuer.isEmpty && pay.asset.alphanum4.isEmpty) else { throw unsupported }
      default: throw unsupported
      }
      if let own, i.account != own { throw notOwn }
      return data
    case .polkadot:
      // No sender field: the signature itself names the wallet.
      let i = try PolkadotSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty, case .balanceCall(let b)? = i.messageOneof, case .transfer? = b.messageOneof else { throw unsupported }
      return data
    case .near:
      var i = try NEARSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty, i.publicKey.isEmpty, i.actions.count == 1, case .transfer? = i.actions[0].payload else { throw unsupported }
      if let own, i.signerID != own { throw notOwn }
      guard let publicKey else { return data }
      i.publicKey = publicKey
      return try i.serializedData()
    case .ton:
      // The wallet contract is derived from the public key, so it is always this wallet's.
      var i = try TheOpenNetworkSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty, i.publicKey.isEmpty, i.walletVersion == .walletV4R2, i.messages.count == 1, i.messages[0].stateInit.isEmpty else { throw unsupported }
      switch i.messages[0].payload {
      case nil: break
      case .jettonTransfer(let j)?: guard j.customPayload.isEmpty else { throw unsupported }
      default: throw unsupported
      }
      guard let publicKey else { return data }
      i.publicKey = publicKey
      return try i.serializedData()
    case .aptos:
      let i = try AptosSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty, i.anyEncoded.isEmpty, case .transfer? = i.transactionPayload else { throw unsupported }
      if let own, i.sender.lowercased() != own.lowercased() { throw notOwn }
      return data
    case .sui:
      let i = try SuiSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty else { throw unsupported }
      switch i.transactionPayload {
      case .paySui?, .payAllSui?: break
      default: throw unsupported
      }
      if let own, i.signer.lowercased() != own.lowercased() { throw notOwn }
      return data
    case .cardano:
      // Like Bitcoin: change and every input are forced to the wallet's own address.
      var i = try CardanoSigningInput(serializedBytes: data)
      guard i.privateKey.isEmpty, i.hasTransferMessage, !i.hasPlan, !i.hasRegisterStakingKey, !i.hasDelegate, !i.hasWithdraw,
            !i.hasDeregisterStakingKey, !i.hasVoteDelegation, i.extraOutputs.isEmpty, i.auxiliaryData.isEmpty, !i.utxos.isEmpty else { throw unsupported }
      guard let own else { return data }
      i.transferMessage.changeAddress = own
      for n in i.utxos.indices { i.utxos[n].address = own }
      return try i.serializedData()
    default:
      throw WalletError.invalid("this network can't be signed here")
    }
  }

  // MARK: EVM gasless (EIP-7702 + EntryPoint 0.8)

  /// Foxsafe's EVM fee rule, compiled in on purpose: an app update can't change it.
  enum EvmFeePolicy {
    static let entryPoint = "0x4337084d9e255ff0702461cf8895ce9e3b5ff108"
    /// The only contract a wallet may be upgraded to (eth-infinitism Simple7702Account, audited).
    static let delegate = "0xe6Cae83BdE06E4c305530e199D7217f42808555B"
    static let feeWallet = "0x4fe28082398c2ddf89c010785e9acd8604ea9607"
    /// App coin → allowed chain ids (Base also allows Base Sepolia for tests).
    static let chains: [UInt32: [UInt64]] = [60: [1], 20000714: [56], 8453: [8453, 84532], 966: [137], 10042221: [42161], 10000070: [10]]
    /// Chain id → tokens that can pay the fee (lowercase) → decimals. Stablecoins, and Tether Gold (XAUT) on Ethereum.
    static let tokens: [UInt64: [String: Int]] = [
      1: ["0xdac17f958d2ee523a2206206994597c13d831ec7": 6, "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48": 6, "0x68749665ff8d2d112fa859aa293f07a622782f38": 6],
      56: ["0x55d398326f99059ff775485246999027b3197955": 18, "0x8ac76a51cc950d9822d68b83fe1ad97b32cd580d": 18],
      8453: ["0x833589fcd6edb6e08f4c7c32d4f71b54bda02913": 6],
      137: ["0xc2132d05d31c914a87c6611c10748aeb04b58e8f": 6, "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359": 6],
      42161: ["0xfd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9": 6, "0xaf88d065e77c8cc2239327c5edb3a432268e5831": 6],
      10: ["0x94b008aa00579c1307b0ef2c499ad98a8ce58e58": 6, "0x01bff41798a0bcf287b996046ca68b395dbc1071": 6, "0x0b2c639c533813f4aa9d7837caf62653d097ff85": 6],
      84532: ["0x036cbd53842c5426634e7929541ec2318f3dcf7e": 6],
    ]
    static let maxFeeUnits = 5 // whole tokens: the cap for every stablecoin
    /// Tokens that are not worth a dollar have their own fee cap, in the token's smallest units
    /// (chain id → contract → cap). Tether Gold: 1,500 units = 0.0015 XAUT (founder, 7 Dec 2026).
    static let feeCaps: [UInt64: [String: String]] = [1: ["0x68749665ff8d2d112fa859aa293f07a622782f38": "1500"]]
    /// The most Foxsafe's fee may be for this token, as a decimal string of smallest units.
    static func feeCap(chainId: UInt64, token: String, decimals: Int) -> String {
      feeCaps[chainId]?[token] ?? String(maxFeeUnits) + String(repeating: "0", count: decimals)
    }
    /// For the app: the tokens THIS build takes the fee in (chain id → contracts, lowercase). The app offers a
    /// token only when it is in this list, so an app update can't offer one an older build would refuse.
    static var feeTokens: [String: [String]] {
      Dictionary(uniqueKeysWithValues: tokens.map { (String($0.key), $0.value.keys.sorted()) })
    }
  }

  /// Signs a gasless EVM send with ONE Face ID: the EntryPoint 0.8 operation and, on a
  /// wallet's first use, the EIP-7702 upgrade to the built-in Simple7702Account. Refuses unless
  /// the operation is exactly [token.transfer(to, amount), token.transfer(Foxsafe, fee ≤ the token's cap)],
  /// sent by this wallet and paid for by a paymaster (SPEC §7.3).
  /// `request` JSON: {token, to, amount, fee, upgradeNonce (-1 = already upgraded)}.
  func signGaslessEvm(id: String, coin raw: UInt32, typedData: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("gasless transfer refused: \(why)") }
    guard let coin = CoinType(rawValue: raw), coin.blockchain == .ethereum, let allowedChains = EvmFeePolicy.chains[raw] else { throw bad("network") }
    guard let td = try JSONSerialization.jsonObject(with: Data(typedData.utf8)) as? [String: Any],
          let domain = td["domain"] as? [String: Any], let message = td["message"] as? [String: Any],
          td["primaryType"] as? String == "PackedUserOperation",
          let req = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any] else { throw bad("unreadable") }

    let chainId = (domain["chainId"] as? NSNumber)?.uint64Value ?? UInt64("\(domain["chainId"] ?? "")") ?? 0
    guard allowedChains.contains(chainId),
          (domain["verifyingContract"] as? String)?.lowercased() == EvmFeePolicy.entryPoint,
          domain["name"] as? String == "ERC4337", domain["version"] as? String == "1" else { throw bad("not EntryPoint 0.8 on this network") }
    guard let token = (req["token"] as? String)?.lowercased(), let decimals = EvmFeePolicy.tokens[chainId]?[token],
          let tokenWord = Self.addressWord(token), let toWord = Self.addressWord(req["to"] as? String ?? ""),
          let amount = Self.uint256(req["amount"] as? String ?? ""), let fee = Self.uint256(req["fee"] as? String ?? ""),
          let cap = Self.uint256(EvmFeePolicy.feeCap(chainId: chainId, token: token, decimals: decimals)) else { throw bad("parameters") }
    let zero = Data(repeating: 0, count: 32)
    guard amount != zero, fee != zero, fee == cap || fee.lexicographicallyPrecedes(cap) else { throw bad("the fee is above the limit") }
    let expected = Self.gaslessCallData(token: tokenWord, to: toWord, amount: amount, fee: fee, feeWallet: Self.addressWord(EvmFeePolicy.feeWallet)!)
    guard (message["callData"] as? String)?.lowercased() == expected else { throw bad("the transaction is not exactly the payment plus Foxsafe's fee") }
    guard let pad = message["paymasterAndData"] as? String, pad.count >= 42 else { throw bad("no paymaster: it would spend your own gas") }
    let upgradeNonce = (req["upgradeNonce"] as? NSNumber)?.int64Value ?? -1
    let initCode = (message["initCode"] as? String ?? "0x").lowercased()
    guard upgradeNonce >= 0 ? initCode == EvmFeePolicy.delegate.lowercased() : (initCode == "0x" || initCode.isEmpty) else { throw bad("unexpected account upgrade") }
    let sender = (message["sender"] as? String ?? "").lowercased()
    let checked = try Self.checkedJSON(td)
    let known = SendSummary.knownTokens["evm:\(chainId)"]?[token]
    var summary = SendSummary(kind: .send, network: SendSummary.networkName(coin), symbol: known?.0, decimals: known?.1 ?? decimals, contract: token)
    summary.amount = SendSummary.decimal(amount)
    summary.to = (req["to"] as? String ?? "").lowercased()
    summary.value = SendSummary.decimal(fee)
    try confirmSend(summary, lang: Self.sendHint(req["hint"] as? String).lang, feeIsToken: true, hint: req["hint"] as? String)

    return try withSecrets([id], reason: "Confirm the transfer and its network fee") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      guard sender == coin.deriveAddress(privateKey: key).lowercased() else { throw bad("not sent by this wallet") }
      var sig = EthereumMessageSigner.signTypedMessage(privateKey: key, messageJson: checked)
      if !sig.hasPrefix("0x") { sig = "0x" + sig }
      guard sig.count == 132 else { throw WalletError.crypto("signing failed") }
      var out: [String: Any] = ["signature": sig]
      if upgradeNonce >= 0 {
        guard let json = Eip7702.signAuthorization(chainId: Self.minimalBytes(chainId), contractAddress: EvmFeePolicy.delegate,
                                                   nonce: Self.minimalBytes(UInt64(upgradeNonce)), privateKey: key.data.hexString),
              let a = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { throw WalletError.crypto("upgrade signing failed") }
        out["authorization"] = ["r": a["r"] ?? "", "s": a["s"] ?? "", "yParity": a["yParity"] ?? ""]
      }
      return String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!
    }
  }

  // MARK: Safe multi-sig owner signatures (EIP-712 SafeTx)

  /// Foxsafe's Safe signing rule, compiled in on purpose: an app update can't loosen it (SPEC §7.7).
  enum SafePolicy {
    /// App coin → chain ids where this phone signs for Safe accounts (Sepolia and Base Sepolia for tests).
    static let chains: [UInt32: [UInt64]] = [60: [1, 11155111], 8453: [8453, 84532], 10042221: [42161], 10000070: [10], 966: [137], 20000714: [56], 10009000: [43114], 10000100: [100]]
    /// The only contracts a Safe may delegatecall: Safe's official MultiSendCallOnly (1.4.1; 1.3.0 and its L2 address).
    static let batchContracts: Set<String> = ["0x9641d764fc13c8b624c04430c7356c1c7c8102e2", "0x40a2accbd92bca938b02010e17a5b8929b49130d", "0xa1dabef33b3b82c7814b6d82a79e50f4ac44102b"]
    /// Calls on the Safe itself that hand control of it to other code.
    static let blockedSelfCalls = ["setGuard(address)", "setModuleGuard(address)", "enableModule(address)", "disableModule(address,address)",
                                   "setFallbackHandler(address)", "changeMasterCopy(address)", "setup(address[],uint256,address,bytes,address,address,uint256,address)"]
    static let safeTxFields = ["to:address", "value:uint256", "data:bytes", "operation:uint8", "safeTxGas:uint256", "baseGas:uint256",
                               "gasPrice:uint256", "gasToken:address", "refundReceiver:address", "nonce:uint256"]
    static let zeroAddress = "0x0000000000000000000000000000000000000000"
  }

  /// Signs ONE Safe transaction as an owner (EIP-712 `SafeTx`), after Face ID. Refuses before Face ID unless:
  /// the network is one Foxsafe supports for Safe, the domain is exactly {chainId, verifyingContract = this Safe},
  /// there is no gas refund (gasPrice, gasToken, refundReceiver all zero), delegatecall goes only to Safe's
  /// MultiSendCallOnly, and no call (also inside a batch) changes the Safe's guard, modules, fallback handler or
  /// singleton. `request` JSON: {safe, chainId}. Returns JSON {signature (v = 27/28), signer}.
  func signSafe(id: String, coin raw: UInt32, typedData: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("Safe signature refused: \(why)") }
    guard let coin = CoinType(rawValue: raw), coin.blockchain == .ethereum, let allowedChains = SafePolicy.chains[raw] else { throw bad("network") }
    guard let td = try JSONSerialization.jsonObject(with: Data(typedData.utf8)) as? [String: Any],
          let types = td["types"] as? [String: Any], let domain = td["domain"] as? [String: Any], let message = td["message"] as? [String: Any],
          td["primaryType"] as? String == "SafeTx",
          let req = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any] else { throw bad("unreadable") }
    func fields(_ name: String) -> [String] {
      ((types[name] as? [[String: Any]]) ?? []).map { "\($0["name"] as? String ?? ""):\($0["type"] as? String ?? "")" }
    }
    guard fields("SafeTx") == SafePolicy.safeTxFields, Set(fields("EIP712Domain")) == ["chainId:uint256", "verifyingContract:address"],
          Set(types.keys) == ["EIP712Domain", "SafeTx"], Set(domain.keys) == ["chainId", "verifyingContract"] else { throw bad("not a Safe transaction") }
    func dec(_ v: Any?) -> String? {
      if let n = v as? NSNumber { return n.stringValue }
      if let s = v as? String, !s.isEmpty, s.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) { return s }
      return nil
    }
    let safe = (req["safe"] as? String ?? "").lowercased()
    guard let chainId = dec(domain["chainId"]).flatMap({ UInt64($0) }), chainId == dec(req["chainId"]).flatMap({ UInt64($0) }),
          allowedChains.contains(chainId) else { throw bad("wrong network") }
    guard Self.addressWord(safe) != nil, (domain["verifyingContract"] as? String)?.lowercased() == safe else { throw bad("not this Safe") }
    guard dec(message["gasPrice"]) == "0", (message["gasToken"] as? String)?.lowercased() == SafePolicy.zeroAddress,
          (message["refundReceiver"] as? String)?.lowercased() == SafePolicy.zeroAddress else { throw bad("gas refunds are not allowed") }
    guard let to = (message["to"] as? String)?.lowercased(), Self.addressWord(to) != nil, dec(message["value"]) != nil, dec(message["nonce"]) != nil,
          dec(message["safeTxGas"]) != nil, dec(message["baseGas"]) != nil, let op = dec(message["operation"]).flatMap({ Int($0) }) else { throw bad("unreadable") }
    let dataHex = (message["data"] as? String ?? "0x").lowercased()
    guard dataHex.hasPrefix("0x"), let data = dataHex.count == 2 ? Data() : Data(hexString: String(dataHex.dropFirst(2))) else { throw bad("unreadable data") }
    if let why = Self.safeCallProblem(to: to, operation: op, data: data, safe: safe, depth: 0) { throw bad(why) }
    let checked = try Self.checkedJSON(td)

    return try withSecrets([id], reason: "Approve this shared wallet transaction") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      var sig = EthereumMessageSigner.signTypedMessage(privateKey: key, messageJson: checked)
      if sig.hasPrefix("0x") { sig = String(sig.dropFirst(2)) }
      guard sig.count == 130, var bytes = Data(hexString: sig) else { throw WalletError.crypto("signing failed") }
      if bytes[64] < 27 { bytes[64] += 27 }
      let out: [String: Any] = ["signature": "0x" + bytes.hexString, "signer": coin.deriveAddress(privateKey: key)]
      return String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!
    }
  }

  /// Why a call from a Safe is refused, or nil when it may be signed. Batches (multiSend) are checked call by call.
  static func safeCallProblem(to: String, operation: Int, data: Data, safe: String, depth: Int) -> String? {
    switch operation {
    case 0:
      if to == safe, data.count >= 4 {
        let selector = data.prefix(4)
        for sig in SafePolicy.blockedSelfCalls where Hash.keccak256(data: Data(sig.utf8)).prefix(4) == selector {
          return "it would change who controls this Safe (\(sig.split(separator: "(")[0]))"
        }
      }
      return nil
    case 1:
      guard depth == 0, SafePolicy.batchContracts.contains(to) else { return "it hands control to another contract (delegatecall)" }
      // multiSend(bytes): selector, offset, length, then packed [operation(1) to(20) value(32) length(32) data].
      guard data.count >= 68, data.prefix(4) == Data([0x8d, 0x80, 0xff, 0x0a]) else { return "unreadable batch" }
      let b = [UInt8](data)
      func word(_ at: Int) -> Int? {
        guard at + 32 <= b.count, b[at..<(at + 24)].allSatisfy({ $0 == 0 }) else { return nil }
        return b[(at + 24)..<(at + 32)].reduce(0) { $0 << 8 | Int($1) }
      }
      guard let offset = word(4), let length = word(4 + offset), 4 + offset + 32 + length <= b.count else { return "unreadable batch" }
      var i = 4 + offset + 32
      let end = i + length
      while i < end {
        guard i + 85 <= end, let n = word(i + 53), i + 85 + n <= end else { return "unreadable batch" }
        let innerOp = Int(b[i])
        let innerTo = "0x" + Data(b[(i + 1)..<(i + 21)]).hexString
        if innerOp != 0 { return "a batch step hands control to another contract" }
        if let why = safeCallProblem(to: innerTo, operation: 0, data: Data(b[(i + 85)..<(i + 85 + n)]), safe: safe, depth: depth + 1) { return why }
        i += 85 + n
      }
      return nil
    default:
      return "unknown operation"
    }
  }

  // MARK: Polymarket (prediction markets on Polygon, SPEC §7.11)

  /// Foxsafe's Polymarket rule, compiled in on purpose: an app update can't loosen it (SPEC §7.11).
  /// The only way the app may sign anything for Polymarket.
  enum PolymarketPolicy {
    static let coin: UInt32 = 966 // Polygon
    static let chainId = "137"
    /// Foxsafe's Polymarket builder code (bytes32, lowercase 0x…; public, from the founder's builder
    /// profile, 16 Nov 2026). Every order must carry exactly this code, which earns Foxsafe's fee.
    static let builderCode = "0x200dd1f35b63047f5e80336dbc8ddffbf617fac25fc9a81ebd3168ca38ac4cb4"
    static let zero32 = "0x" + String(repeating: "0", count: 64)
    static let loginMessage = "This message attests that I control the given wallet"
    static let pUSD = "0xc011a7e12a19f7b1f670d46f03b03f3342e82dfb"
    static let usdcE = "0x2791bca1f2de4661ed88a30c99a7a9449aa84174"
    static let conditionalTokens = "0x4d97dcd97ec945f40cf65f87097ace5ea0476045"
    static let positionManager = "0x006f54f7f9a22e0000cc2ab60031000000ae9fef"
    static let exchangeV2a = "0xe111180000d2663c0091e4f400237545b87b996b"
    static let exchangeV2b = "0xe2222d279d744050d28e00520010520000310f59"
    static let exchangeV3 = "0xe3333700ca9d93003f00f0f71f8515005f6c00aa"
    static let collateralAdapter = "0xada100db00ca00073811820692005400218fce1f"
    static let negRiskCollateralAdapter = "0xada2005600dec949baf300f4c6120000bdb6eaab"
    static let protocolV2Router = "0x12121212006e4cd160d18e3f00711da5c3372600"
    static let collateralOfframp = "0x2957922eb93258b93368531d39facca3b4dc5854"
    static let autoRedeemOperator = "0xa1200000d0002264c9a1698e001292d00e1b00af"
    static let binaryModule = "0x1000008dd9001b968442c1000017eae6e0da00ba"
    static let negRiskModule = "0x200000900045e3b6259600682756002200028933"
    /// Order domains: "version:verifyingContract".
    static let exchanges: Set<String> = ["3:" + exchangeV3, "2:" + exchangeV2a, "2:" + exchangeV2b]
    static let approveSpenders: Set<String> = [exchangeV2a, exchangeV2b, exchangeV3, collateralAdapter, negRiskCollateralAdapter, protocolV2Router, collateralOfframp]
    static let ctfOperators: Set<String> = [exchangeV2a, exchangeV2b, collateralAdapter, negRiskCollateralAdapter, autoRedeemOperator, binaryModule, negRiskModule]
    static let positionOperators: Set<String> = [protocolV2Router, exchangeV3, autoRedeemOperator]
    static let redeemContracts: Set<String> = [collateralAdapter, negRiskCollateralAdapter]
    // Function selectors: the first 4 bytes of keccak256(signature); test/polymarket.test.ts recomputes them.
    static let approve = "095ea7b3" // approve(address,uint256)
    static let setApprovalForAll = "a22cb465" // setApprovalForAll(address,bool)
    static let redeemPositions = "01b7037c" // redeemPositions(address,bytes32,bytes32,uint256[])
    static let redeem = "d217a3cc" // redeem(bytes31,uint256,uint256)
    static let transfer = "a9059cbb" // transfer(address,uint256)
    static let unwrap = "8cc7104f" // unwrap(address,address,uint256)
    static let maxCalls = 20
    static let maxDeadlineSeconds: UInt64 = 3600
    /// Largest order amount or pUSD move, in 6-decimal units (10^15 = 1,000,000,000.000000).
    static let maxAmount: UInt64 = 1_000_000_000_000_000
    static let maxLabel = 80
    static let domainFields = ["name:string", "version:string", "chainId:uint256", "verifyingContract:address"]
    static let loginTypes: [String: [String]] = [
      "EIP712Domain": ["name:string", "version:string", "chainId:uint256"],
      "ClobAuth": ["address:address", "timestamp:string", "nonce:uint256", "message:string"],
    ]
    static let orderTypes: [String: [String]] = [
      "EIP712Domain": domainFields,
      "Order": ["salt:uint256", "maker:address", "signer:address", "tokenId:uint256", "makerAmount:uint256", "takerAmount:uint256",
                "side:uint8", "signatureType:uint8", "timestamp:uint256", "metadata:bytes32", "builder:bytes32"],
      "TypedDataSign": ["contents:Order", "name:string", "version:string", "chainId:uint256", "verifyingContract:address", "salt:bytes32"],
    ]
    static let batchTypes: [String: [String]] = [
      "EIP712Domain": domainFields,
      "Batch": ["wallet:address", "nonce:uint256", "deadline:uint256", "calls:Call[]"],
      "Call": ["target:address", "value:uint256", "data:bytes"],
    ]
  }

  /// A uint from typed data as a plain decimal string: a decimal string below 2^256, or a JSON whole number up to 2^53.
  static func pmUint(_ v: Any?) -> String? {
    if let n = v as? NSNumber {
      guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      let s = n.stringValue
      guard !s.isEmpty, s.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let u = UInt64(s), u <= 1 << 53 else { return nil }
      return String(u)
    }
    guard let s = v as? String, uint256(s) != nil else { return nil }
    let t = s.drop(while: { $0 == "0" })
    return t.isEmpty ? "0" : String(t)
  }

  static func pmHex(_ v: Any?, bytes: Int?) -> String? {
    guard let s = (v as? String)?.lowercased(), s.hasPrefix("0x") else { return nil }
    let h = s.dropFirst(2)
    guard h.count % 2 == 0, h.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { return nil }
    if let bytes, h.count != bytes * 2 { return nil }
    return s
  }

  static func pmAddress(_ v: Any?) -> String? { pmHex(v, bytes: 20) }

  /// 6-decimal units as text: 5500000 → "5.5" (money: "5.50").
  static func pmUnits(_ n: UInt64, money: Bool) -> String {
    let whole = n / 1_000_000, frac = n % 1_000_000
    guard frac > 0 else { return String(whole) }
    var f = String(frac)
    f = String(repeating: "0", count: 6 - f.count) + f
    while f.hasSuffix("0") { f.removeLast() }
    if money && f.count == 1 { f += "0" }
    return "\(whole).\(f)"
  }

  /// The app's label (e.g. "Yes · Will X happen?") made safe for the Face ID prompt: control and invisible
  /// format characters become spaces, spaces are collapsed, at most 80 characters (code points).
  static func pmLabel(_ v: Any?) -> String {
    guard let s = v as? String else { return "" }
    let space: Unicode.Scalar = " "
    var out = String.UnicodeScalarView()
    for u in s.unicodeScalars {
      let c: Unicode.Scalar
      switch u.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator: c = space
      default: c = u
      }
      if c == space && (out.isEmpty || out.last == space) { continue }
      out.append(c)
    }
    var t = Array(out.prefix(PolymarketPolicy.maxLabel))
    while t.last == space { t.removeLast() }
    var r = String.UnicodeScalarView()
    r.append(contentsOf: t)
    return String(r)
  }

  enum PolymarketCall { case setup, claim, move(UInt64) }

  /// What one Deposit Wallet call does, or throws why it is refused. Calldata is decoded by hand, exact length.
  static func polymarketCall(target: String, data: Data, own: String) throws -> PolymarketCall {
    let bad = { (why: String) in WalletError.invalid("Polymarket signature refused: \(why)") }
    let P = PolymarketPolicy.self
    let b = [UInt8](data)
    guard b.count >= 4 else { throw bad("a call Foxsafe does not allow") }
    let selector = Data(b[0..<4]).hexString
    func word(_ i: Int) -> ArraySlice<UInt8>? { 4 + 32 * i + 32 <= b.count ? b[(4 + 32 * i)..<(4 + 32 * i + 32)] : nil }
    func address(_ i: Int) -> String? {
      guard let w = word(i), w.prefix(12).allSatisfy({ $0 == 0 }) else { return nil }
      return "0x" + Data(w.suffix(20)).hexString
    }
    func small(_ i: Int) -> UInt64? {
      guard let w = word(i), w.prefix(24).allSatisfy({ $0 == 0 }) else { return nil }
      return w.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
    func size(_ words: Int) throws { guard b.count == 4 + 32 * words else { throw bad("unreadable call") } }
    switch (target, selector) {
    case (P.pUSD, P.approve):
      try size(2)
      guard let spender = address(0), P.approveSpenders.contains(spender) else { throw bad("approval for an unknown spender") }
      return .setup
    case (P.conditionalTokens, P.setApprovalForAll), (P.positionManager, P.setApprovalForAll):
      try size(2)
      let allowed = target == P.conditionalTokens ? P.ctfOperators : P.positionOperators
      guard let op = address(0), allowed.contains(op) else { throw bad("approval for an unknown operator") }
      guard let flag = small(1), flag <= 1 else { throw bad("unreadable call") }
      return .setup
    case (let t, P.redeemPositions) where P.redeemContracts.contains(t):
      // collateralToken, parentCollectionId, conditionId, offset (0x80), then indexSets: length + items.
      guard let offset = small(3), offset == 128, let n = small(4), (1...256).contains(n) else { throw bad("unreadable call") }
      try size(5 + Int(n))
      guard address(0) == P.pUSD else { throw bad("redeem with another collateral") }
      guard let parent = word(1), parent.allSatisfy({ $0 == 0 }) else { throw bad("redeem of a nested position") }
      return .claim
    case (P.protocolV2Router, P.redeem):
      try size(3)
      guard let cond = word(0), cond.last == 0 else { throw bad("unreadable call") } // bytes31: last byte is padding
      guard let outcome = small(1), outcome <= 1 else { throw bad("redeem of an unknown outcome") }
      return .claim
    case (P.pUSD, P.transfer):
      try size(2)
      guard address(0) == own else { throw bad("a transfer to someone else") }
      guard let amount = small(1), amount <= P.maxAmount else { throw bad("amount too large") }
      return .move(amount)
    case (P.collateralOfframp, P.unwrap):
      try size(3)
      guard address(0) == P.usdcE else { throw bad("unwrap to another token") }
      guard address(1) == own else { throw bad("unwrap to someone else") }
      guard let amount = small(2), amount <= P.maxAmount else { throw bad("amount too large") }
      return .move(amount)
    default:
      throw bad("a call Foxsafe does not allow")
    }
  }

  /// Signs ONE Polymarket EIP-712 message, after Face ID. Refuses before Face ID unless the coin is Polygon,
  /// every chainId is 137 and it is exactly one of (SPEC §7.11):
  /// - kind "login": Polymarket's CLOB login (ClobAuth) for this wallet's own address,
  /// - kind "order": a Deposit Wallet order (ERC-7739 TypedDataSign over Order, signatureType 3) on one of the
  ///   three CTF exchanges, maker = signer = the deposit wallet, Foxsafe's builder code,
  /// - kind "batch": a Deposit Wallet batch (1–20 calls, no POL, deadline within an hour) of only the allowed
  ///   approvals, redeems, and moves of pUSD / USDC.e to this wallet's own address.
  /// What is signed is rebuilt here from the checked values, so two JSON readers can't disagree about it.
  /// `request` JSON: {kind, depositWallet?, label?}. Returns JSON {signature (v = 27/28), signer, prompt}.
  func signPolymarket(id: String, coin raw: UInt32, typedData: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("Polymarket signature refused: \(why)") }
    guard raw == PolymarketPolicy.coin, let coin = CoinType(rawValue: raw) else { throw bad("wrong network") }
    // This wallet's own address, from the public addresses stored with it (no secret needed).
    let stored = try load(id).addresses[String(account)]
    guard let own = (stored?[String(raw)] ?? stored?["60"])?.lowercased(), Self.pmAddress(own) != nil else { throw bad("this wallet has no Polygon address") }
    let (json, prompt) = try Self.polymarketCheck(typedData: typedData, request: request, own: own, now: UInt64(max(0, Date().timeIntervalSince1970)))

    return try withSecrets([id], reason: prompt) { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      let signer = coin.deriveAddress(privateKey: key)
      guard signer.lowercased() == own else { throw bad("not this wallet") }
      var sig = EthereumMessageSigner.signTypedMessage(privateKey: key, messageJson: json)
      if sig.hasPrefix("0x") { sig = String(sig.dropFirst(2)) }
      guard sig.count == 130, var bytes = Data(hexString: sig) else { throw WalletError.crypto("signing failed") }
      if bytes[64] < 27 { bytes[64] += 27 }
      let out: [String: Any] = ["signature": "0x" + bytes.hexString, "signer": signer, "prompt": prompt]
      return String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!
    }
  }

  /// The Polymarket rule itself (no keys, no storage): checks `typedData` against `request` for the wallet `own`
  /// (lowercase 0x address) at time `now` (unix seconds). Returns the canonical JSON to sign and the prompt.
  static func polymarketCheck(typedData: String, request: String, own: String, now: UInt64) throws -> (json: String, prompt: String) {
    let bad = { (why: String) in WalletError.invalid("Polymarket signature refused: \(why)") }
    let P = PolymarketPolicy.self
    guard let td = try? JSONSerialization.jsonObject(with: Data(typedData.utf8)) as? [String: Any],
          let types = td["types"] as? [String: Any], let domain = td["domain"] as? [String: Any], let message = td["message"] as? [String: Any],
          let primary = td["primaryType"] as? String,
          let req = try? JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any] else { throw bad("unreadable") }
    func fields(_ name: String) -> [String] {
      ((types[name] as? [[String: Any]]) ?? []).map { "\($0["name"] as? String ?? ""):\($0["type"] as? String ?? "")" }
    }
    func typesAre(_ want: [String: [String]]) -> Bool {
      Set(types.keys) == Set(want.keys) && want.allSatisfy { fields($0.key) == $0.value }
    }
    func typesJSON(_ t: [String: [String]]) -> [String: Any] {
      t.mapValues { $0.map { f -> [String: String] in let p = f.split(separator: ":"); return ["name": String(p[0]), "type": String(p[1])] } }
    }
    guard Self.pmUint(domain["chainId"]) == P.chainId else { throw bad("wrong network") }

    let kind = req["kind"] as? String ?? ""
    var canonical: [String: Any] = ["primaryType": primary]
    let prompt: String
    switch kind {
    case "login":
      guard primary == "ClobAuth", typesAre(P.loginTypes), Set(domain.keys) == ["name", "version", "chainId"],
            domain["name"] as? String == "ClobAuthDomain", domain["version"] as? String == "1",
            Set(message.keys) == ["address", "timestamp", "nonce", "message"] else { throw bad("not a Polymarket login") }
      guard message["message"] as? String == P.loginMessage else { throw bad("the login message is not Polymarket's") }
      guard let address = Self.pmAddress(message["address"]), address == own else { throw bad("the login is not for this wallet") }
      guard let ts = message["timestamp"] as? String, (1...20).contains(ts.count), ts.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
            let nonce = Self.pmUint(message["nonce"]) else { throw bad("unreadable") }
      canonical["types"] = typesJSON(P.loginTypes)
      canonical["domain"] = ["name": "ClobAuthDomain", "version": "1", "chainId": P.chainId]
      canonical["message"] = ["address": address, "timestamp": ts, "nonce": nonce, "message": P.loginMessage]
      prompt = "Sign in to Polymarket"

    case "order":
      guard primary == "TypedDataSign", typesAre(P.orderTypes), Set(domain.keys) == ["name", "version", "chainId", "verifyingContract"],
            domain["name"] as? String == "Polymarket CTF Exchange",
            Set(message.keys) == ["contents", "name", "version", "chainId", "verifyingContract", "salt"],
            let c = message["contents"] as? [String: Any],
            Set(c.keys) == Set(P.orderTypes["Order"]!.map { String($0.split(separator: ":")[0]) }) else { throw bad("not a Polymarket order") }
      guard let version = domain["version"] as? String, let exchange = Self.pmAddress(domain["verifyingContract"]),
            P.exchanges.contains("\(version):\(exchange)") else { throw bad("not a Polymarket exchange") }
      guard message["name"] as? String == "DepositWallet", message["version"] as? String == "1",
            Self.pmHex(message["salt"], bytes: 32) == P.zero32 else { throw bad("not a deposit wallet order") }
      guard Self.pmUint(message["chainId"]) == P.chainId else { throw bad("wrong network") }
      guard let wallet = Self.pmAddress(req["depositWallet"]), Self.pmAddress(message["verifyingContract"]) == wallet,
            Self.pmAddress(c["maker"]) == wallet, Self.pmAddress(c["signer"]) == wallet else { throw bad("not your deposit wallet") }
      guard Self.pmUint(c["signatureType"]) == "3" else { throw bad("wrong signature type") }
      guard let side = Self.pmUint(c["side"]), side == "0" || side == "1" else { throw bad("wrong side") }
      guard let makerS = Self.pmUint(c["makerAmount"]), let takerS = Self.pmUint(c["takerAmount"]), let maker = UInt64(makerS), let taker = UInt64(takerS),
            maker > 0, taker > 0, maker <= P.maxAmount, taker <= P.maxAmount else { throw bad("bad amount") }
      guard let builder = Self.pmHex(c["builder"], bytes: 32), builder == (P.builderCode.isEmpty ? P.zero32 : P.builderCode.lowercased()) else {
        throw bad("wrong builder code")
      }
      guard let salt = Self.pmUint(c["salt"]), let tokenId = Self.pmUint(c["tokenId"]), let timestamp = Self.pmUint(c["timestamp"]),
            let metadata = Self.pmHex(c["metadata"], bytes: 32) else { throw bad("unreadable") }
      canonical["types"] = typesJSON(P.orderTypes)
      canonical["domain"] = ["name": "Polymarket CTF Exchange", "version": version, "chainId": P.chainId, "verifyingContract": exchange]
      canonical["message"] = [
        "contents": ["salt": salt, "maker": wallet, "signer": wallet, "tokenId": tokenId, "makerAmount": makerS, "takerAmount": takerS,
                     "side": side, "signatureType": "3", "timestamp": timestamp, "metadata": metadata, "builder": builder],
        "name": "DepositWallet", "version": "1", "chainId": P.chainId, "verifyingContract": wallet, "salt": P.zero32,
      ] as [String: Any]
      var text: String
      if side == "0" {
        let tenths = (maker * 1000 + taker / 2) / taker // price in tenths of a cent
        let price = tenths % 10 == 0 ? String(tenths / 10) : "\(tenths / 10).\(tenths % 10)"
        text = "Buy \(Self.pmUnits(taker, money: false)) shares for up to $\(Self.pmUnits(maker, money: true)) (\(price)¢ each)"
      } else {
        text = "Sell \(Self.pmUnits(maker, money: false)) shares for at least $\(Self.pmUnits(taker, money: true))"
      }
      let label = Self.pmLabel(req["label"])
      if !label.isEmpty { text += " · " + label }
      prompt = text

    case "batch":
      guard primary == "Batch", typesAre(P.batchTypes), Set(domain.keys) == ["name", "version", "chainId", "verifyingContract"],
            domain["name"] as? String == "DepositWallet", domain["version"] as? String == "1",
            Set(message.keys) == ["wallet", "nonce", "deadline", "calls"] else { throw bad("not a deposit wallet batch") }
      guard let wallet = Self.pmAddress(req["depositWallet"]), Self.pmAddress(domain["verifyingContract"]) == wallet,
            Self.pmAddress(message["wallet"]) == wallet else { throw bad("not your deposit wallet") }
      guard let nonce = Self.pmUint(message["nonce"]), let deadlineS = Self.pmUint(message["deadline"]) else { throw bad("unreadable") }
      guard let deadline = UInt64(deadlineS), deadline <= now + P.maxDeadlineSeconds else { throw bad("the deadline is more than an hour away") }
      guard let calls = message["calls"] as? [[String: Any]], (1...P.maxCalls).contains(calls.count) else { throw bad("a batch has 1 to 20 calls") }
      var setup = false, claim = false, moved: UInt64 = 0, moves = false
      var out: [[String: Any]] = []
      for call in calls {
        guard Set(call.keys) == ["target", "value", "data"], let target = Self.pmAddress(call["target"]), let value = Self.pmUint(call["value"]),
              let dataHex = Self.pmHex(call["data"], bytes: nil), let data = Data(hexString: String(dataHex.dropFirst(2))) ?? (dataHex == "0x" ? Data() : nil) else {
          throw bad("unreadable call")
        }
        guard value == "0" else { throw bad("a call sends POL") }
        switch try Self.polymarketCall(target: target, data: data, own: own) {
        case .setup: setup = true
        case .claim: claim = true
        case .move(let amount): moves = true; moved += amount
        }
        out.append(["target": target, "value": "0", "data": dataHex])
      }
      canonical["types"] = typesJSON(P.batchTypes)
      canonical["domain"] = ["name": "DepositWallet", "version": "1", "chainId": P.chainId, "verifyingContract": wallet]
      canonical["message"] = ["wallet": wallet, "nonce": nonce, "deadline": deadlineS, "calls": out] as [String: Any]
      var parts: [String] = []
      if setup { parts.append("Set up Predictions") }
      if claim { parts.append("Claim winnings") }
      if moves { parts.append("Move $\(Self.pmUnits(moved, money: true)) to your Foxsafe wallet") }
      prompt = parts.joined(separator: " · ")

    default:
      throw bad("unknown kind")
    }
    return (String(data: try JSONSerialization.data(withJSONObject: canonical), encoding: .utf8)!, prompt)
  }

  // MARK: TRON multisig (account permissions)

  /// Foxsafe's TRON multisig rule, compiled in on purpose (SPEC §7.8).
  enum TronMultisigPolicy {
    static let transfer: UInt64 = 1, trigger: UInt64 = 31, permissionUpdate: UInt64 = 46
    /// USDT and USDC on TRON: the only tokens a multisig send may move.
    static let tokens: Set<String> = ["TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t", "TEkxiTehnzSmSe2XqrBj4w32RUN966rdz8"]
    /// The active permission may only send TRX (1) and call token contracts (31); never change permissions (46).
    static let activeOperations: Data = { var b = Data(repeating: 0, count: 32); b[0] = 0x02; b[3] = 0x80; return b }()
    static let maxFeeLimitSun: UInt64 = 100_000_000
    static let maxExpiryMs: Int64 = 24 * 3_600_000 + 10 * 60_000
  }

  /// A minimal protobuf reader (varint and length-delimited fields only).
  enum PB {
    enum V { case int(UInt64), bytes(Data) }
    static func read(_ d: Data) -> [(Int, V)]? {
      let b = [UInt8](d)
      var i = 0
      var out: [(Int, V)] = []
      func varint() -> UInt64? {
        var r: UInt64 = 0
        var shift: UInt64 = 0
        while i < b.count {
          let x = b[i]
          i += 1
          if shift > 63 { return nil }
          r |= UInt64(x & 0x7f) << shift
          if x & 0x80 == 0 { return r }
          shift += 7
        }
        return nil
      }
      while i < b.count {
        guard let key = varint() else { return nil }
        let field = Int(key >> 3)
        switch key & 7 {
        case 0:
          guard let v = varint() else { return nil }
          out.append((field, .int(v)))
        case 2:
          guard let n = varint(), n <= UInt64(b.count - i) else { return nil }
          out.append((field, .bytes(Data(b[i..<(i + Int(n))]))))
          i += Int(n)
        default:
          return nil
        }
      }
      return out
    }
    static func ints(_ f: [(Int, V)], _ n: Int) -> [UInt64] {
      var r: [UInt64] = []
      for (k, v) in f where k == n { if case let .int(x) = v { r.append(x) } }
      return r
    }
    static func bytes(_ f: [(Int, V)], _ n: Int) -> [Data] {
      var r: [Data] = []
      for (k, v) in f where k == n { if case let .bytes(x) = v { r.append(x) } }
      return r
    }
    /// Only these fields, and each at most once unless listed as repeated (protobuf keeps the LAST copy of a field,
    /// so a second copy could hide what is really signed).
    static func only(_ f: [(Int, V)], _ allowed: Set<Int>, repeated: Set<Int> = []) -> Bool {
      var seen = Set<Int>()
      for (k, _) in f {
        guard allowed.contains(k) else { return false }
        if !repeated.contains(k) { guard seen.insert(k).inserted else { return false } }
      }
      return true
    }
  }

  /// Signs ONE TRON multisig transaction with Face ID. `rawDataHex` is protobuf Transaction.raw; the signature is over its
  /// SHA-256 (the txID). Refused before Face ID unless it is exactly one of:
  /// - kind "send": a TRX transfer, or a USDT/USDC transfer(to, amount), from `account`, with Permission_id `permissionId` (2–9),
  ///   fee limit at most 100 TRX;
  /// - kind "setup": an AccountPermissionUpdate of `account` made by Foxsafe: owner and one active permission with exactly
  ///   `owners` (weight 1 each) and `threshold`, the active one only allowed to send (never to change permissions).
  ///   After Face ID it is also refused if this phone's account is not one of the owners (it would lock itself out).
  /// Always: no other contract, no extra signers or scripts, expiry in the future and at most 24 h away.
  /// `request` JSON: {kind, account, permissionId, owners?, threshold?}. Returns JSON {signature, signer, txID}.
  func signTronMultisig(id: String, rawDataHex: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("TRON multisig refused: \(why)") }
    let P = TronMultisigPolicy.self
    guard let raw = Data(hexString: rawDataHex.hasPrefix("0x") ? String(rawDataHex.dropFirst(2)) : rawDataHex), let top = PB.read(raw),
          let req = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any],
          let kind = req["kind"] as? String, let accountText = req["account"] as? String,
          let accountBytes = Base58.decode(string: accountText), accountBytes.count == 21, accountBytes.first == 0x41 else { throw bad("unreadable") }
    guard PB.only(top, [1, 3, 4, 8, 11, 14, 18], repeated: [11]) else { throw bad("extra parts in the transaction") }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    guard let exp = PB.ints(top, 8).first, Int64(exp) > now, Int64(exp) <= now + P.maxExpiryMs else { throw bad("expired or expires too late") }
    let contracts = PB.bytes(top, 11)
    guard contracts.count == 1, let c = PB.read(contracts[0]), PB.only(c, [1, 2, 5]),
          let type = PB.ints(c, 1).first, let any = PB.bytes(c, 2).first.flatMap(PB.read),
          PB.only(any, [1, 2]), let url = PB.bytes(any, 1).first.flatMap({ String(data: $0, encoding: .utf8) }), let value = PB.bytes(any, 2).first.flatMap(PB.read) else { throw bad("not one contract") }
    let permissionId = PB.ints(c, 5).first ?? 0
    guard PB.bytes(value, 1).first == accountBytes else { throw bad("not from this account") }
    var setupOwners: [String] = []

    switch kind {
    case "send":
      guard let want = (req["permissionId"] as? NSNumber)?.uint64Value, (2...9).contains(want), permissionId == want else { throw bad("wrong permission") }
      if type == P.transfer {
        guard url == "type.googleapis.com/protocol.TransferContract", PB.only(value, [1, 2, 3]), let to = PB.bytes(value, 2).first, to.count == 21, to.first == 0x41,
              let amount = PB.ints(value, 3).first, amount > 0 else { throw bad("not a TRX transfer") }
      } else if type == P.trigger {
        guard url == "type.googleapis.com/protocol.TriggerSmartContract", PB.only(value, [1, 2, 4]), let token = PB.bytes(value, 2).first,
              P.tokens.contains(Base58.encode(data: token)), let data = PB.bytes(value, 4).first, data.count == 68,
              data.prefix(4) == Data([0xa9, 0x05, 0x9c, 0xbb]), data[4..<16].allSatisfy({ $0 == 0 }), data[36..<68].contains(where: { $0 != 0 }) else { throw bad("not a USDT or USDC transfer") }
        guard (PB.ints(top, 18).first ?? 0) <= P.maxFeeLimitSun else { throw bad("fee limit above 100 TRX") }
      } else { throw bad("only sends are allowed") }
    case "setup":
      guard type == P.permissionUpdate, url == "type.googleapis.com/protocol.AccountPermissionUpdateContract", permissionId == 0, PB.only(value, [1, 2, 4], repeated: [4]) else { throw bad("not a permission setup") }
      guard let owners = req["owners"] as? [String], (2...5).contains(owners.count), Set(owners).count == owners.count,
            let threshold = (req["threshold"] as? NSNumber)?.uint64Value, threshold >= 1, threshold <= UInt64(owners.count) else { throw bad("owners or approvals") }
      var ownerBytes: [Data] = []
      for o in owners {
        guard let b = Base58.decode(string: o), b.count == 21, b.first == 0x41 else { throw bad("owner address") }
        ownerBytes.append(b)
      }
      func check(_ perm: Data?, type wantType: UInt64, id wantId: UInt64, name: String, ops: Data?) -> Bool {
        guard let perm, let p = PB.read(perm), PB.only(p, [1, 2, 3, 4, 6, 7], repeated: [7]),
              (PB.ints(p, 1).first ?? 0) == wantType, (PB.ints(p, 2).first ?? 0) == wantId,
              PB.bytes(p, 3).first == Data(name.utf8), PB.ints(p, 4).first == threshold, PB.bytes(p, 6).first == ops else { return false }
        let keys = PB.bytes(p, 7).compactMap(PB.read)
        guard keys.count == ownerBytes.count else { return false }
        for (k, want) in zip(keys, ownerBytes) where !(PB.only(k, [1, 2]) && PB.bytes(k, 1).first == want && PB.ints(k, 2).first == 1) { return false }
        return true
      }
      let actives = PB.bytes(value, 4)
      guard check(PB.bytes(value, 2).first, type: 0, id: 0, name: "owner", ops: nil), actives.count == 1,
            check(actives[0], type: 2, id: 2, name: "active", ops: P.activeOperations) else { throw bad("the permissions are not the ones you confirmed") }
      setupOwners = owners
    default:
      throw bad("unknown kind")
    }

    return try withSecrets([id], reason: kind == "setup" ? "Turn this TRON account into a shared account" : "Approve this shared TRON payment") { records in
      let key = try Self.privateKey(records[0], coin: .tron, account: account)
      let me = CoinType.tron.deriveAddress(privateKey: key)
      if kind == "setup" && !setupOwners.contains(me) { throw bad("this phone's account is not an owner: it would lose control") }
      let digest = Hash.sha256(data: raw)
      guard let sig = key.sign(digest: digest, curve: .secp256k1), sig.count == 65 else { throw WalletError.crypto("signing failed") }
      let out: [String: Any] = ["signature": sig.hexString, "signer": me, "txID": digest.hexString]
      return String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!
    }
  }

  // MARK: dApp signatures (SPEC §7.9)

  /// Foxsafe's dApp signing rule, compiled in on purpose: an app update can't loosen it (SPEC §7.9).
  /// Every dApp request (in-app browser or WalletConnect) is signed by one of the five functions below,
  /// never by an open "sign anything" call.
  enum DappPolicy {
    static let maxMessageBytes = 16_384
    /// Characters that hide or reorder text on screen (bidi overrides, zero-width marks, BOM).
    static let hiddenScalars: Set<UInt32> = [0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                                             0x2060, 0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF]
    /// TRON contract types a dApp may ask for. Never AccountPermissionUpdate (46): it hands the account to another key.
    static let tronContracts: [UInt64: String] = [
      1: "TransferContract", 2: "TransferAssetContract", 4: "VoteWitnessContract", 13: "WithdrawBalanceContract",
      31: "TriggerSmartContract", 54: "FreezeBalanceV2Contract", 55: "UnfreezeBalanceV2Contract",
      56: "WithdrawExpireUnfreezeContract", 57: "DelegateResourceContract", 58: "UnDelegateResourceContract",
      59: "CancelAllUnfreezeV2Contract",
    ]
    static let maxTronExpiryMs: Int64 = 24 * 3_600_000 + 10 * 60_000
    static let tokenPrograms = ["TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA", "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb"]
    /// Permit2 batch permits: several tokens at (near) the maximum amount is the classic one-signature drain.
    static let permit2Batches: Set<String> = ["PermitBatch", "PermitBatchTransferFrom", "PermitBatchWitnessTransferFrom"]
    /// EIP-712 messages that only Foxsafe's own signing functions may sign, never a dApp (primary types; domain names, lowercase).
    static let ownPrimaryTypes: Set<String> = ["PackedUserOperation", "TypedDataSign", "Batch", "ClobAuth"]
    static let ownDomainNames: Set<String> = ["erc4337", "depositwallet", "clobauthdomain", "polymarket ctf exchange"]
  }

  struct DappRequest {
    let origin: String
    let address: String
    let chainId: UInt64?
    let txID: String?
  }

  static func dappRequest(_ json: String) -> DappRequest? {
    guard let r = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
          let origin = (r["origin"] as? String)?.lowercased(), !origin.isEmpty, !origin.contains("/"),
          let address = r["address"] as? String, !address.isEmpty else { return nil }
    return DappRequest(origin: origin, address: address, chainId: dappNumber(r["chainId"]), txID: (r["txID"] as? String)?.lowercased())
  }

  /// A number written as a JSON number, a decimal string or a 0x hex string.
  static func dappNumber(_ v: Any?) -> UInt64? {
    if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.uint64Value }
    guard let s = (v as? String)?.lowercased(), !s.isEmpty else { return nil }
    return s.hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16) : UInt64(s)
  }

  /// The bytes as readable text, or nil: valid UTF-8, at most 16 KB, no control characters except line breaks and tabs,
  /// nothing that hides or reorders text. Hashes, transactions and other binary blobs are never "messages".
  static func dappText(_ bytes: Data) -> String? {
    guard !bytes.isEmpty, bytes.count <= DappPolicy.maxMessageBytes, let s = String(data: bytes, encoding: .utf8) else { return nil }
    for u in s.unicodeScalars {
      let v = u.value
      if v < 0x20 && v != 0x0A && v != 0x0D && v != 0x09 { return nil }
      if v == 0x7F || (0x80...0x9F).contains(v) || DappPolicy.hiddenScalars.contains(v) { return nil }
    }
    return s
  }

  /// EIP-4361 (Ethereum) / Sign-In With Solana text: "<domain> wants you to sign in with your … account:\n<address>".
  /// If the text is one, its domain must be the site asking and its address the signing account.
  static func signInProblem(_ text: String, req: DappRequest, caseSensitive: Bool) -> String? {
    let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
    guard let first = lines.first, let r = first.range(of: " wants you to sign in with your ") else { return nil }
    var domain = String(first[..<r.lowerBound]).lowercased()
    for scheme in ["https://", "http://"] where domain.hasPrefix(scheme) { domain = String(domain.dropFirst(scheme.count)) }
    guard domain == req.origin else { return "this sign-in is for \(domain), not the site asking (\(req.origin))" }
    let address = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespaces) : ""
    guard caseSensitive ? address == req.address : address.lowercased() == req.address.lowercased() else { return "this sign-in is for another account" }
    if let line = lines.first(where: { $0.hasPrefix("Chain ID: ") }) {
      guard let want = req.chainId, dappNumber(String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces)) == want else { return "this sign-in is for another network" }
    }
    return nil
  }

  /// A uint value (number, decimal or hex string) at or above 2^159: an "unlimited" amount.
  static func isHugeAmount(_ v: Any?) -> Bool {
    var word: Data?
    if let n = v as? NSNumber { word = uint256(n.stringValue) }
    if let s = (v as? String)?.lowercased() {
      if s.hasPrefix("0x") {
        let hex = String(s.dropFirst(2))
        if hex.count <= 64, let d = Data(hexString: String(repeating: "0", count: (64 - hex.count)) + hex) { word = d }
      } else { word = uint256(s) }
    }
    guard let w = word, w.count == 32 else { return true }
    return w.prefix(12).contains(where: { $0 != 0 }) || w[12] >= 0x80
  }

  /// Why typed data from a dApp is refused, or nil.
  static func typedDataProblem(_ td: [String: Any], req: DappRequest) -> String? {
    guard let primary = td["primaryType"] as? String, let types = td["types"] as? [String: Any], types[primary] != nil,
          let domain = td["domain"] as? [String: Any], let message = td["message"] as? [String: Any] else { return "unreadable" }
    if primary == "SafeTx" { return "a Safe transaction: open it in Foxsafe's shared wallet screen" }
    // Messages only Foxsafe's own screens may sign (signGaslessEvm, signPolymarket): from a site they could move
    // the tokens of a wallet upgraded for fee-free sends, or a Polymarket deposit wallet.
    let domainName = (domain["name"] as? String ?? "").lowercased()
    if DappPolicy.ownPrimaryTypes.contains(primary) || DappPolicy.ownDomainNames.contains(domainName) {
      return "only Foxsafe's own screens can sign this kind of message"
    }
    if let c = domain["chainId"] {
      guard let want = req.chainId, dappNumber(c) == want else { return "it is for another network" }
    } else if domain["verifyingContract"] != nil {
      return "it names a contract but no network"
    }
    if DappPolicy.permit2Batches.contains(primary) {
      let items = (message["details"] as? [[String: Any]]) ?? (message["permitted"] as? [[String: Any]]) ?? []
      if items.count >= 2 && items.contains(where: { isHugeAmount($0["amount"]) }) {
        return "it gives unlimited use of several of your tokens at once"
      }
    }
    if primary == "OrderComponents" {
      let offerer = (message["offerer"] as? String ?? "").lowercased()
      let consideration = (message["consideration"] as? [[String: Any]]) ?? []
      if !consideration.contains(where: { ($0["recipient"] as? String)?.lowercased() == offerer }) {
        return "it lists your items and you get nothing back"
      }
    }
    return nil
  }

  private static func dappSignedOut(_ sig: String) throws -> String {
    var hex = sig.hasPrefix("0x") ? String(sig.dropFirst(2)) : sig
    guard hex.count == 130, var bytes = Data(hexString: hex) else { throw WalletError.crypto("signing failed") }
    if bytes[64] < 27 { bytes[64] += 27 }
    hex = bytes.hexString
    return "0x" + hex
  }

  /// A readable message from a dApp: EVM `personal_sign` (EIP-191) or a TRON message (TRON's V2 prefix). `messageHex` is the
  /// exact bytes. Refused before Face ID unless the bytes are readable text (dappText) and, for a sign-in message, the
  /// domain is the site asking and the address this account. `request`: {origin, address, chainId?}. Returns the signature hex.
  func signDappMessage(id: String, coin raw: UInt32, messageHex: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("signature refused: \(why)") }
    guard let coin = CoinType(rawValue: raw), [.ethereum, .tron].contains(coin.blockchain) else { throw bad("network") }
    let hex = messageHex.lowercased().hasPrefix("0x") ? String(messageHex.dropFirst(2)) : messageHex
    guard let req = Self.dappRequest(request), let bytes = Data(hexString: hex) else { throw bad("unreadable") }
    guard let text = Self.dappText(bytes) else { throw bad("Foxsafe can only sign readable text, not hidden data") }
    if AgentProof.isProofText(text) { throw AgentProof.refused }
    if XmtpIdentity.isIdentityText(text) { throw XmtpIdentity.refused }
    if let why = Self.signInProblem(text, req: req, caseSensitive: coin.blockchain == .tron) { throw bad(why) }
    return try withSecrets([id], reason: "Sign a message for \(req.origin)") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      guard coin.deriveAddress(privateKey: key).lowercased() == req.address.lowercased() else { throw bad("not the connected account") }
      if coin.blockchain == .tron { return try Self.dappSignedOut(TronMessageSigner.signMessage(privateKey: key, message: text)) }
      return try Self.dappSignedOut(EthereumMessageSigner.signMessage(privateKey: key, message: "0x" + bytes.hexString))
    }
  }

  /// EIP-712 typed data from a dApp (`eth_signTypedData_v4`). Refused before Face ID if it is for another network, names
  /// a contract without a network, is a Safe transaction, or matches a known drainer pattern (typedDataProblem).
  /// `request`: {origin, address, chainId}. Returns the signature hex (v = 27/28).
  func signDappTypedData(id: String, coin raw: UInt32, typedData: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("signature refused: \(why)") }
    guard let coin = CoinType(rawValue: raw), coin.blockchain == .ethereum else { throw bad("network") }
    guard let req = Self.dappRequest(request), req.chainId != nil,
          let td = try? JSONSerialization.jsonObject(with: Data(typedData.utf8)) as? [String: Any] else { throw bad("unreadable") }
    if let why = Self.typedDataProblem(td, req: req) { throw bad(why) }
    let checked = try Self.checkedJSON(td)
    return try withSecrets([id], reason: "Sign for \(req.origin)") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      guard coin.deriveAddress(privateKey: key).lowercased() == req.address.lowercased() else { throw bad("not the connected account") }
      return try Self.dappSignedOut(EthereumMessageSigner.signTypedMessage(privateKey: key, messageJson: checked))
    }
  }

  /// An EVM transaction a dApp asked to send, as a Trust Wallet Core SigningInput built without a key. Refused before
  /// Face ID unless: the chain id is the connected network, it is a plain or EIP-1559 transaction (no account abstraction,
  /// no EIP-7702 delegation of the account), and it is a value transfer or a contract call / deployment.
  /// `request`: {origin, address, chainId}. Returns the SigningOutput (base64).
  func signDappEvm(id: String, coin raw: UInt32, inputBase64: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("transaction refused: \(why)") }
    guard let coin = CoinType(rawValue: raw), coin.blockchain == .ethereum else { throw bad("network") }
    guard let req = Self.dappRequest(request), let want = req.chainId, let data = Data(base64Encoded: inputBase64),
          let input = try? EthereumSigningInput(serializedBytes: data) else { throw bad("unreadable") }
    guard input.chainID.count <= 8, input.chainID.reduce(UInt64(0), { $0 << 8 | UInt64($1) }) == want else { throw bad("it is for another network") }
    guard input.txMode == .legacy || input.txMode == .enveloped, !input.hasEip7702Authorization, input.userOperationOneof == nil,
          input.privateKey.isEmpty else { throw bad("it would turn your account into a smart account or use another signer") }
    switch input.transaction.transactionOneof {
    case .transfer?: guard !input.toAddress.isEmpty else { throw bad("no receiver") }
    case .contractGeneric?: break
    default: throw bad("unsupported transaction")
    }
    try confirmSend(SendSummary.read([data], coin: coin, hintTo: nil), lang: Self.sendHint(dappHint(request)).lang, site: req.origin, hint: dappHint(request))
    return try withSecrets([id], reason: "Confirm the transaction for \(req.origin)") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      guard coin.deriveAddress(privateKey: key).lowercased() == req.address.lowercased() else { throw bad("not the connected account") }
      return try Self.signOne(data, key: key, coin: coin)
    }
  }

  /// A Solana message or a transaction a dApp built. `kind` "message": readable text only (dappText), sign-in domain
  /// checked; returns {signature}. `kind` "transaction": the whole serialized transaction (legacy or v0); refused before
  /// Face ID unless this account is one of its required signers, and if any instruction hands this account to a program
  /// (System Assign) or hands one of its token accounts to someone else (Token SetAuthority by this account).
  /// `request`: {origin, address}. Returns {signature (base58), transaction (base64, our signature filled in)}.
  func signDappSolana(id: String, kind: String, payloadBase64: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("Solana signature refused: \(why)") }
    guard let req = Self.dappRequest(request), let me = Base58.decodeNoCheck(string: req.address), me.count == 32,
          let payload = Data(base64Encoded: payloadBase64) else { throw bad("unreadable") }
    var tx = [UInt8](payload)
    var signAt: Int?
    var message = payload
    switch kind {
    case "message":
      guard let text = Self.dappText(payload) else { throw bad("Foxsafe can only sign readable text, not hidden data") }
      if AgentProof.isProofText(text) { throw AgentProof.refused }
      if XmtpIdentity.isIdentityText(text) { throw XmtpIdentity.refused }
      if let why = Self.signInProblem(text, req: req, caseSensitive: true) { throw bad(why) }
    case "transaction":
      guard let parsed = Self.solanaTransaction(tx) else { throw bad("unreadable transaction") }
      guard let idx = parsed.keys.firstIndex(of: me), idx < parsed.requiredSigners else { throw bad("this account doesn't sign it") }
      if let why = Self.solanaProblem(parsed, me: me) { throw bad(why) }
      signAt = parsed.signaturesAt + idx * 64
      message = Data(tx[parsed.messageAt...])
    default:
      throw bad("unknown kind")
    }
    return try withSecrets([id], reason: kind == "message" ? "Sign a message for \(req.origin)" : "Confirm the transaction for \(req.origin)") { records in
      let key = try Self.privateKey(records[0], coin: .solana, account: account)
      guard key.getPublicKeyEd25519().data == me else { throw bad("not the connected account") }
      guard let sig = key.sign(digest: message, curve: .ed25519), sig.count == 64 else { throw WalletError.crypto("signing failed") }
      var out: [String: Any] = ["signature": Base58.encodeNoCheck(data: sig)]
      if let at = signAt {
        tx.replaceSubrange(at..<(at + 64), with: [UInt8](sig))
        out["transaction"] = Data(tx).base64EncodedString()
      }
      return String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!
    }
  }

  // MARK: XMTP chat sign-in texts (SPEC §7.15, build 23)

  /// XMTP ties a chat identity to an Ethereum address with a readable text the wallet signs ("XMTP : Authenticate to
  /// inbox …", e.g. "- Grant messaging access to app (ID: <device key>)"). A site that gets it signed adds its own device to
  /// the user's chat identity, then reads and writes their messages. The dApp signers refuse every such text, anywhere
  /// and in any case. Markers from libxmtp crates/xmtp_id/src/associations/unsigned_actions.rs (header, footer) plus the
  /// old XMTP V2 texts. Mirrors src/xmtpIdentity.ts and the Kotlin XmtpIdentity.
  enum XmtpIdentity {
    /// Lowercase.
    static let markers = ["xmtp : authenticate to inbox", "xmtp.org/signatures", "xmtp : create identity", "xmtp : enable identity"]
    static let refused = WalletError.invalid("signature refused: this is an XMTP chat sign-in, and signing it would let the site read and send your chat messages. Foxsafe never signs it for a site")

    /// Literal (UTF-16) search, as AgentProof: a combining mark after a marker can't hide it.
    static func isIdentityText(_ text: String) -> Bool {
      let low = text.lowercased()
      return markers.contains { low.range(of: $0, options: .literal) != nil }
    }
  }

  // MARK: AI agent connect proof (SPEC §7.14, build 23)

  /// The text Foxsafe's server (mcp.thefoxsafe.com, proofMessage) checks to know the phone owns the addresses an AI agent
  /// connects to. Only signAgentProof signs it, building it here; the dApp signers refuse any text that contains it, so a
  /// site can't get it signed for an attacker's pairing.
  enum AgentProof {
    static let site = "mcp.thefoxsafe.com"
    /// Lowercase; refused anywhere in a dApp message, in any case.
    static let marker = "connect an ai agent to this wallet"
    static let refused = WalletError.invalid("signature refused: this text can only be signed from Foxsafe's own AI agents screen")
    static let pairingChars = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-".utf8)

    static func text(pairingId: String, address: String) -> String {
      ["Foxsafe: connect an AI agent to this wallet.", "", "Address: \(address)", "Code: \(pairingId)", "Site: \(site)", "",
       "Signing this is free and moves no money."].joined(separator: "\n")
    }

    /// "pr_" and 22 of A–Z a–z 0–9 _ - (checked by hand: a regex "$" also matches before a final line break).
    static func isPairingId(_ s: String) -> Bool {
      let b = Array(s.utf8)
      return b.count == 25 && b.starts(with: Array("pr_".utf8)) && b.dropFirst(3).allSatisfy { pairingChars.contains($0) }
    }

    /// Literal (UTF-16) search: Swift's `contains` compares whole characters, so a combining mark after the phrase would hide it.
    static func isProofText(_ text: String) -> Bool { text.lowercased().range(of: marker, options: .literal) != nil }
  }

  /// Proves to Foxsafe's server that this account is the wallet an AI agent connects to: signs AgentProof.text for the
  /// account's own address and `pairingId`, built here (the app never passes text). EVM (any EVM coin) and TRON:
  /// EIP-191 personal_sign / TRON message V2, 0x signature with v = 27/28. Solana (501): ed25519 over the UTF-8 bytes,
  /// base58. Refused before Face ID unless the coin is one of these and `pairingId` is valid. Returns {address, signature}.
  func signAgentProof(id: String, coin raw: UInt32, pairingId: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("agent proof refused: \(why)") }
    guard let coin = CoinType(rawValue: raw), [.ethereum, .tron, .solana].contains(coin.blockchain) else { throw bad("network") }
    guard AgentProof.isPairingId(pairingId) else { throw bad("unreadable code") }
    return try withSecrets([id], reason: "Connect an AI agent") { records in
      let key = try Self.privateKey(records[0], coin: coin, account: account)
      let address = coin.deriveAddress(privateKey: key)
      let text = AgentProof.text(pairingId: pairingId, address: address)
      let signature: String
      switch coin.blockchain {
      case .solana:
        guard let sig = key.sign(digest: Data(text.utf8), curve: .ed25519), sig.count == 64 else { throw WalletError.crypto("signing failed") }
        signature = Base58.encodeNoCheck(data: sig)
      case .tron:
        signature = try Self.dappSignedOut(TronMessageSigner.signMessage(privateKey: key, message: text))
      default:
        signature = try Self.dappSignedOut(EthereumMessageSigner.signMessage(privateKey: key, message: "0x" + Data(text.utf8).hexString))
      }
      return String(data: try JSONSerialization.data(withJSONObject: ["address": address, "signature": signature]), encoding: .utf8)!
    }
  }

  struct SolanaTx {
    let signaturesAt: Int
    let messageAt: Int
    let requiredSigners: Int
    let keys: [Data]
    let instructions: [(program: Int, accounts: [Int], data: Data)]
  }

  /// Reads a serialized Solana transaction (legacy or v0): signature slots, header, static keys, instructions.
  static func solanaTransaction(_ b: [UInt8]) -> SolanaTx? {
    var i = 0
    func compact() -> Int? {
      var v = 0, shift = 0
      while i < b.count, shift <= 14 {
        let x = Int(b[i]); i += 1
        v |= (x & 0x7f) << shift
        if x & 0x80 == 0 { return v }
        shift += 7
      }
      return nil
    }
    func take(_ n: Int) -> [UInt8]? {
      guard n >= 0, i + n <= b.count else { return nil }
      defer { i += n }
      return Array(b[i..<(i + n)])
    }
    guard let sigCount = compact() else { return nil }
    let signaturesAt = i
    guard take(sigCount * 64) != nil else { return nil }
    let messageAt = i
    guard i < b.count else { return nil }
    if b[i] & 0x80 != 0 {
      guard b[i] & 0x7f == 0 else { return nil } // only v0
      i += 1
    }
    guard let header = take(3), let n = compact(), n > 0 else { return nil }
    var keys: [Data] = []
    for _ in 0..<n { guard let k = take(32) else { return nil }; keys.append(Data(k)) }
    guard Int(header[0]) == sigCount, sigCount <= n, take(32) != nil, let ixCount = compact() else { return nil }
    var instructions: [(program: Int, accounts: [Int], data: Data)] = []
    for _ in 0..<ixCount {
      guard let p = take(1), let ac = compact(), let accounts = take(ac), let dl = compact(), let data = take(dl) else { return nil }
      guard Int(p[0]) < n else { return nil } // a program id is always a static key
      instructions.append((program: Int(p[0]), accounts: accounts.map { Int($0) }, data: Data(data)))
    }
    return SolanaTx(signaturesAt: signaturesAt, messageAt: messageAt, requiredSigners: sigCount, keys: keys, instructions: instructions)
  }

  /// Instructions that take control of this account or its tokens.
  static func solanaProblem(_ tx: SolanaTx, me: Data) -> String? {
    let system = Data(repeating: 0, count: 32)
    let tokens = DappPolicy.tokenPrograms.compactMap { Base58.decodeNoCheck(string: $0) }
    func key(_ idx: Int) -> Data? { idx < tx.keys.count ? tx.keys[idx] : nil }
    for ix in tx.instructions {
      let program = tx.keys[ix.program]
      if program == system, ix.data.count >= 4 {
        let kind = ix.data.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        if (kind == 1 || kind == 10), let first = ix.accounts.first, key(first) == me { return "it hands your account to a program" }
      }
      if tokens.contains(program), ix.data.first == 6, ix.accounts.count >= 2, key(ix.accounts[1]) == me {
        return "it hands one of your token accounts to someone else"
      }
    }
    return nil
  }

  /// The `hint` string inside a dApp request JSON ({…, hint: "{\"lang\":…}"}), if any.
  private func dappHint(_ request: String) -> String? {
    (try? JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any])?["hint"] as? String
  }

  /// A dApp's TRON transaction (protobuf raw data) for the secure screen: TRX or a token transfer, else "not a simple send".
  static func tronRawSummary(type: UInt64, value: [(Int, PB.V)]) -> SendSummary {
    let network = SendSummary.networkName(.tron)
    var s = SendSummary(kind: .other, network: network)
    let addr = { (d: Data?) -> String in d.map { Base58.encode(data: $0) } ?? "" }
    if type == 1, let to = PB.bytes(value, 2).first, let amount = PB.ints(value, 3).first {
      s.kind = .send; s.symbol = "TRX"; s.decimals = 6; s.amount = String(amount); s.to = addr(to)
    } else if type == 31, let contract = PB.bytes(value, 2).first {
      let c = addr(contract)
      let callValue = PB.ints(value, 3).first ?? 0
      let d = [UInt8](PB.bytes(value, 4).first ?? Data())
      if callValue == 0, d.count == 68, Array(d[0..<4]) == [0xa9, 0x05, 0x9c, 0xbb], d[4..<15].allSatisfy({ $0 == 0 }), d[15] == 0 || d[15] == 0x41 {
        let known = SendSummary.knownTokens["tron"]?[c]
        s.kind = .send; s.symbol = known?.0; s.decimals = known?.1; s.contract = c
        s.amount = SendSummary.decimal(Data(d[36..<68])); s.to = Base58.encode(data: Data([0x41] + d[16..<36]))
      } else {
        s.to = c
        if callValue > 0 { s.value = String(callValue); s.symbol = "TRX"; s.decimals = 6 }
      }
    }
    return s
  }

  /// A TRON transaction a dApp built (`rawDataHex` = protobuf Transaction.raw; the signature is over its SHA-256, the txID).
  /// Refused before Face ID unless it is exactly one contract of an allowed type (never a permission change), from this
  /// account, with the normal permission (multisig goes through signTronMultisig), no extra signers or scripts, expiring
  /// within 24 h, and — when `request.txID` is given — that txID. `request`: {origin, address, txID?}. Returns {signature, txID}.
  func signDappTron(id: String, rawDataHex: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("TRON transaction refused: \(why)") }
    guard let req = Self.dappRequest(request), let raw = Data(hexString: rawDataHex.hasPrefix("0x") ? String(rawDataHex.dropFirst(2)) : rawDataHex),
          let top = PB.read(raw), let accountBytes = Base58.decode(string: req.address), accountBytes.count == 21, accountBytes.first == 0x41 else { throw bad("unreadable") }
    guard PB.only(top, [1, 3, 4, 8, 10, 11, 14, 18], repeated: [11]) else { throw bad("extra signers or scripts in the transaction") }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    guard let exp = PB.ints(top, 8).first, Int64(exp) > now, Int64(exp) <= now + DappPolicy.maxTronExpiryMs else { throw bad("expired or expires too late") }
    let contracts = PB.bytes(top, 11)
    guard contracts.count == 1, let c = PB.read(contracts[0]), PB.only(c, [1, 2, 3, 4, 5]),
          let type = PB.ints(c, 1).first, let any = PB.bytes(c, 2).first.flatMap(PB.read), PB.only(any, [1, 2]),
          let url = PB.bytes(any, 1).first.flatMap({ String(data: $0, encoding: .utf8) }), let value = PB.bytes(any, 2).first.flatMap(PB.read) else { throw bad("not one contract") }
    guard let name = DappPolicy.tronContracts[type], url == "type.googleapis.com/protocol.\(name)" else {
      throw bad(type == 46 ? "it would hand control of your account to another key" : "this kind of TRON transaction isn't allowed")
    }
    guard (PB.ints(c, 5).first ?? 0) == 0 else { throw bad("it uses a shared-account permission") }
    guard PB.bytes(value, 1).first == accountBytes else { throw bad("not from this account") }
    let digest = Hash.sha256(data: raw)
    if let want = req.txID, want != digest.hexString { throw bad("the transaction is not the one shown") }
    try confirmSend(Self.tronRawSummary(type: type, value: value), lang: Self.sendHint(dappHint(request)).lang, site: req.origin, hint: dappHint(request))
    return try withSecrets([id], reason: "Confirm the transaction for \(req.origin)") { records in
      let key = try Self.privateKey(records[0], coin: .tron, account: account)
      guard CoinType.tron.deriveAddress(privateKey: key) == req.address else { throw bad("not the connected account") }
      guard let sig = key.sign(digest: digest, curve: .secp256k1), sig.count == 65 else { throw WalletError.crypto("signing failed") }
      let out: [String: Any] = ["signature": sig.hexString, "txID": digest.hexString]
      return String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!
    }
  }

  // MARK: Solana gasless (Pimlico paymaster pays SOL fees and rent)

  /// Foxsafe's Solana fee rule, compiled in on purpose: an app update can't change it.
  enum SolanaFeePolicy {
    static let feeWallet = "3DvVfRtM2SR49P6zkdA59g78BYsjXtnaKgvaUK1CPMnj"
    /// Stablecoin mints that can pay the fee → decimals.
    static let tokens: [String: UInt8] = ["Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB": 6, "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v": 6]
    static let maxFeeUnits: UInt64 = 5 // whole tokens
    static let tokenProgram = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
    static let ataProgram = "ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL"
    static let systemProgram = "11111111111111111111111111111111"
    static let computeBudgetProgram = "ComputeBudget111111111111111111111111111111"
  }

  /// Signs a gasless Solana send with ONE Face ID. The message is rebuilt here from the user's
  /// choices (layout in server/src/gasless/solana/message.ts) and must match the server's byte for
  /// byte: [compute budget, (create receiver / fee account, rent paid by the paymaster),
  /// transferChecked(payment), transferChecked(Foxsafe fee ≤ 5)]. The paymaster is only the fee payer;
  /// the user is a read-only signer (SPEC §7.4). `request` JSON: {to, mint, amount, fee, feePayer,
  /// blockhash, toIsTokenAccount, createRecipient, createFeeAccount, computeUnitLimit, computeUnitPrice}.
  func signGaslessSolana(id: String, messageBase64: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("gasless transfer refused: \(why)") }
    guard let message = Data(base64Encoded: messageBase64),
          let req = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any] else { throw bad("unreadable") }
    let str = { (k: String) in req[k] as? String ?? "" }
    let num = { (k: String) -> UInt64? in (req[k] as? NSNumber)?.uint64Value ?? UInt64(str(k)) }
    let flag = { (k: String) in (req[k] as? NSNumber)?.boolValue ?? false }
    let mint = str("mint"), to = str("to"), feePayer = str("feePayer"), blockhash = str("blockhash")
    guard let decimals = SolanaFeePolicy.tokens[mint] else { throw bad("this token can't pay the fee") }
    guard let amount = num("amount"), amount > 0, let fee = num("fee"), fee > 0,
          fee <= SolanaFeePolicy.maxFeeUnits * UInt64(pow(10.0, Double(decimals))) else { throw bad("the fee is above 5") }
    guard let cuLimit = num("computeUnitLimit"), cuLimit <= 1_400_000, let cuPrice = num("computeUnitPrice"), cuPrice <= 10_000_000 else { throw bad("compute budget") }
    for k in [to, feePayer, blockhash] where Base58.decodeNoCheck(string: k)?.count != 32 { throw bad("address") }
    if flag("toIsTokenAccount") && flag("createRecipient") { throw bad("inconsistent receiver") }
    // The message is compared byte for byte below, after Face ID; the screen shows the same checked values.
    let known = SendSummary.knownTokens["solana"]?[mint]
    var summary = SendSummary(kind: .send, network: SendSummary.networkName(.solana), symbol: known?.0, decimals: known?.1 ?? Int(decimals), contract: mint)
    summary.amount = String(amount)
    summary.to = to
    summary.value = String(fee)
    try confirmSend(summary, lang: Self.sendHint(str("hint")).lang, feeIsToken: true, hint: str("hint"))

    return try withSecrets([id], reason: "Confirm the transfer and its network fee") { records in
      let key = try Self.privateKey(records[0], coin: .solana, account: account)
      let user = CoinType.solana.deriveAddress(privateKey: key)
      guard feePayer != user, feePayer != SolanaFeePolicy.feeWallet else { throw bad("the paymaster can't be you or Foxsafe") }
      guard let userAta = SolanaAddress(string: user)?.defaultTokenAddress(tokenMintAddress: mint),
            let feeAta = SolanaAddress(string: SolanaFeePolicy.feeWallet)?.defaultTokenAddress(tokenMintAddress: mint),
            let destination = flag("toIsTokenAccount") ? to : SolanaAddress(string: to)?.defaultTokenAddress(tokenMintAddress: mint) else { throw bad("token accounts") }
      guard destination != userAta, destination != feeAta else { throw bad("receiver") }
      let expected = try Self.gaslessSolanaMessage(
        feePayer: feePayer, user: user, mint: mint, decimals: decimals, userAta: userAta, destination: destination,
        recipientOwner: flag("createRecipient") ? to : nil, feeAta: feeAta, createFeeAccount: flag("createFeeAccount"),
        amount: amount, fee: fee, blockhash: blockhash, cuLimit: UInt32(cuLimit), cuPrice: cuPrice)
      guard expected == message else { throw bad("the transaction is not exactly the payment plus Foxsafe's fee") }
      guard let signature = key.sign(digest: message, curve: .ed25519), signature.count == 64 else { throw WalletError.crypto("signing failed") }
      return Base58.encodeNoCheck(data: signature)
    }
  }

  // MARK: PAX Gold on Solana (the rule itself is in GoldSwap.swift)

  /// The owner's token account for a mint, under the mint's own token program (PAX Gold is a Token-2022 mint).
  static func goldSwapAccount(_ owner: String, _ mint: String) -> String? {
    guard let a = SolanaAddress(string: owner) else { return nil }
    return mint == GoldSwap.paxg ? a.token2022Address(tokenMintAddress: mint) : a.defaultTokenAddress(tokenMintAddress: mint)
  }

  /// The rule's verdict on a message, WITHOUT a screen, Face ID or any key: the same `GoldSwap.check` the signing
  /// call runs. The app uses it before Review ("would this phone sign it?") so it carries no copy of the rule;
  /// the self-test runs the shared test vectors through it. Returns JSON {ok, why?} plus what the bytes say.
  static func goldSwapCheck(messageBase64: String, request: String) -> String {
    var out: [String: Any] = ["ok": false]
    if let message = Data(base64Encoded: messageBase64), let req = (try? JSONSerialization.jsonObject(with: Data(request.utf8))) as? [String: Any] {
      let str = { (k: String) in req[k] as? String ?? "" }
      do {
        let c = try GoldSwap.check([UInt8](message), direction: str("direction"), stable: str("stable"), balanceBefore: str("balanceBefore"), ata: goldSwapAccount)
        out = ["ok": true, "direction": c.buy ? "buy" : "sell", "first": c.first, "stable": c.stable == GoldSwap.usdc ? "USDC" : "USDT", "user": c.user,
               "amount": String(c.amount), "minimum": String(c.minimum), "fee": String(c.fee), "level": c.level]
      } catch let r as GoldSwap.Refused { out["why"] = r.why } catch { out["why"] = "unreadable" }
    } else { out["why"] = "unreadable" }
    return String(data: (try? JSONSerialization.data(withJSONObject: out)) ?? Data("{\"ok\":false}".utf8), encoding: .utf8)!
  }

  /// Signs ONE swap between USDC or USDT and PAX Gold with ONE Face ID. `messageBase64` is the v0 message the app
  /// built from Jupiter's answer, with the two placeholders where the one-time helper key and its account go.
  /// Order of work: check every byte (GoldSwap.check) → the secure screen, drawn from those bytes → Face ID →
  /// make the helper key from the system's random source → write it and its account over the placeholders →
  /// sign with this account's key and with the helper key → the helper key is destroyed. No call returns the
  /// helper key before signing, and its secret never leaves this function.
  /// `request` JSON (advisory): {direction: "buy"|"sell", stable: "USDC"|"USDT", balanceBefore, hint}.
  /// Returns JSON {message (base64, final), userSignature, helperSignature, helperKey} (base58).
  func signGoldSwapSolana(id: String, messageBase64: String, request: String, account: UInt32) throws -> String {
    lock.lock(); defer { lock.unlock() }
    let bad = { (why: String) in WalletError.invalid("gold swap refused: \(why)") }
    guard let message = Data(base64Encoded: messageBase64),
          let req = (try? JSONSerialization.jsonObject(with: Data(request.utf8))) as? [String: Any] else { throw bad("unreadable") }
    let str = { (k: String) in req[k] as? String ?? "" }
    let ata = Self.goldSwapAccount
    guard GoldSwap.entriesHashNow() == GoldSwap.entriesHash else { throw bad("the compiled address list is damaged") }
    // The library's account derivation must give the known account (entry 5) before anything is derived with it.
    guard ata(GoldSwap.feeWallet, GoldSwap.usdc) == GoldSwap.entries[5] else { throw bad("token accounts can't be derived on this phone") }
    let checked: GoldSwap.Checked
    do {
      checked = try GoldSwap.check([UInt8](message), direction: str("direction"), stable: str("stable"), balanceBefore: str("balanceBefore"), ata: ata)
    } catch let r as GoldSwap.Refused { throw bad(r.why) }
    // For this account: first against the public address stored with the wallet (no secret needed), so a message
    // for another wallet is refused before any screen; then again against the key itself, after Face ID.
    // (Accounts whose Solana address is not stored are decided by the key alone, below.)
    if let stored = try load(id).addresses[String(account)]?["501"], stored != checked.user { throw bad("not this account") }
    for var screen in GoldSwap.screens(checked, lang: Self.sendHint(str("hint")).lang) {
      screen.markHex = Self.sendHintColour(str("hint"))
      guard try SecureSendScreen.confirm(screen) else { throw WalletError.invalid("send cancelled") }
    }
    return try withSecrets([id], reason: checked.buy ? "Confirm buying gold" : "Confirm selling gold") { records in
      let key = try Self.privateKey(records[0], coin: .solana, account: account)
      guard CoinType.solana.deriveAddress(privateKey: key) == checked.user else { throw bad("not this account") }
      // The one-time helper key: random, used for these two signatures only, wiped when `helper` is released
      // (the library zeroes a PrivateKey's bytes when it is freed), on every way out of this block.
      let helper = PrivateKey()
      let helperKey = helper.getPublicKeyEd25519().data
      let helperAddress = Base58.encodeNoCheck(data: helperKey)
      guard helperKey.count == 32, ![checked.user, checked.feePayer, GoldSwap.feeWallet].contains(helperAddress),
            let helperAccount = ata(helperAddress, checked.payMint).flatMap({ Base58.decodeNoCheck(string: $0) }), helperAccount.count == 32 else { throw bad("helper account") }
      var final = [UInt8](message)
      final.replaceSubrange(checked.keyOffset..<(checked.keyOffset + 32), with: [UInt8](helperKey))
      final.replaceSubrange(checked.accountOffset..<(checked.accountOffset + 32), with: [UInt8](helperAccount))
      let signed = Data(final)
      guard let userSignature = key.sign(digest: signed, curve: .ed25519), userSignature.count == 64,
            let helperSignature = helper.sign(digest: signed, curve: .ed25519), helperSignature.count == 64 else { throw WalletError.crypto("signing failed") }
      let out: [String: Any] = ["message": signed.base64EncodedString(), "userSignature": Base58.encodeNoCheck(data: userSignature),
                                "helperSignature": Base58.encodeNoCheck(data: helperSignature), "helperKey": helperAddress]
      return String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!
    }
  }

  /// Byte-for-byte twin of server/src/gasless/solana/message.ts (legacy message, fixed account order).
  static func gaslessSolanaMessage(feePayer: String, user: String, mint: String, decimals: UInt8, userAta: String, destination: String,
                                   recipientOwner: String?, feeAta: String, createFeeAccount: Bool, amount: UInt64, fee: UInt64,
                                   blockhash: String, cuLimit: UInt32, cuPrice: UInt64) throws -> Data {
    let P = SolanaFeePolicy.self
    var readonly = [mint, P.tokenProgram, P.computeBudgetProgram]
    if recipientOwner != nil || createFeeAccount { readonly += [P.ataProgram, P.systemProgram] }
    if let owner = recipientOwner { readonly.append(owner) }
    if createFeeAccount { readonly.append(P.feeWallet) }
    let keys = [feePayer, user, userAta, destination, feeAta] + readonly
    guard Set(keys).count == keys.count else { throw WalletError.invalid("gasless transfer refused: accounts must be distinct") }
    func idx(_ k: String) -> UInt8 { UInt8(keys.firstIndex(of: k)!) }
    func compact(_ n: Int) -> Data {
      var out = Data(), v = n
      while true { let b = UInt8(v & 0x7f); v >>= 7; if v == 0 { out.append(b); return out }; out.append(b | 0x80) }
    }
    func le<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
    func ix(_ program: String, _ accounts: [String], _ data: Data) -> Data {
      Data([idx(program)]) + compact(accounts.count) + Data(accounts.map(idx)) + compact(data.count) + data
    }
    func transferChecked(_ dest: String, _ value: UInt64) -> Data { ix(P.tokenProgram, [userAta, mint, dest, user], Data([12]) + le(value) + Data([decimals])) }
    func createAta(_ ata: String, _ owner: String) -> Data { ix(P.ataProgram, [feePayer, ata, owner, mint, P.systemProgram, P.tokenProgram], Data([1])) }
    var instructions = [ix(P.computeBudgetProgram, [], Data([2]) + le(cuLimit)), ix(P.computeBudgetProgram, [], Data([3]) + le(cuPrice))]
    if let owner = recipientOwner { instructions.append(createAta(destination, owner)) }
    if createFeeAccount { instructions.append(createAta(feeAta, P.feeWallet)) }
    instructions += [transferChecked(destination, amount), transferChecked(feeAta, fee)]
    var out = Data([2, 1, UInt8(readonly.count)]) + compact(keys.count)
    for k in keys { guard let b = Base58.decodeNoCheck(string: k), b.count == 32 else { throw WalletError.invalid("bad address") }; out += b }
    guard let hash = Base58.decodeNoCheck(string: blockhash), hash.count == 32 else { throw WalletError.invalid("bad blockhash") }
    out += hash + compact(instructions.count)
    for i in instructions { out += i }
    return out
  }

  /// executeBatch([token.transfer(to, amount), token.transfer(feeWallet, fee)]), ABI-encoded by hand.
  static func gaslessCallData(token: Data, to: Data, amount: Data, fee: Data, feeWallet: Data) -> String {
    func num(_ n: Int) -> Data { var d = Data(repeating: 0, count: 32); d[31] = UInt8(n & 0xff); d[30] = UInt8((n >> 8) & 0xff); return d }
    func transfer(_ a: Data, _ v: Data) -> Data { Data([0xa9, 0x05, 0x9c, 0xbb]) + a + v } // 68 bytes
    func tuple(_ target: Data, _ data: Data) -> Data { target + num(0) + num(0x60) + num(68) + data + Data(repeating: 0, count: 28) }
    let body = Data([0x34, 0xfc, 0xd5, 0xbe]) + num(0x20) + num(2) + num(0x40) + num(0x40 + 224)
      + tuple(token, transfer(to, amount)) + tuple(token, transfer(feeWallet, fee))
    return "0x" + body.hexString
  }

  /// The JSON text of an object this code has already parsed and checked. Apple's reader keeps the FIRST copy of a
  /// key written twice and Trust Wallet Core's signer the LAST, so signing the app's own text could sign something
  /// the rule never saw. Signing this text instead means the two can't differ (security audit 15 Nov 2026).
  static func checkedJSON(_ object: [String: Any]) throws -> String {
    guard JSONSerialization.isValidJSONObject(object), let text = String(data: try JSONSerialization.data(withJSONObject: object), encoding: .utf8) else {
      throw WalletError.invalid("unreadable")
    }
    return text
  }

  /// "0x" + 40 hex → 32-byte ABI word.
  static func addressWord(_ a: String) -> Data? {
    let hex = a.lowercased().hasPrefix("0x") ? String(a.dropFirst(2)) : a
    guard hex.count == 40, let d = Data(hexString: hex) else { return nil }
    return Data(repeating: 0, count: 12) + d
  }

  /// Decimal string → 32-byte big-endian word (nil if not a whole number below 2^256).
  static func uint256(_ s: String) -> Data? {
    guard !s.isEmpty, s.count <= 78, s.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
    var bytes = [UInt8](repeating: 0, count: 32)
    for ch in s.utf8 {
      var carry = Int(ch) - 48
      for i in stride(from: 31, through: 0, by: -1) {
        let v = Int(bytes[i]) * 10 + carry
        bytes[i] = UInt8(v & 0xff)
        carry = v >> 8
      }
      if carry != 0 { return nil }
    }
    return Data(bytes)
  }

  static func minimalBytes(_ n: UInt64) -> Data {
    var v = n.bigEndian
    return Data(bytes: &v, count: 8).drop(while: { $0 == 0 })
  }

  private static func signOne(_ input: Data, key: PrivateKey, coin: CoinType) throws -> String {
    if coin.blockchain == .bitcoin || coin.blockchain == .bitcoinCash { return try signBitcoin(input, key: key, coin: coin) }
    let pre = try TxCompilerPreSigningOutput(serializedBytes: TransactionCompiler.preImageHashes(coinType: coin, txInputData: input))
    guard pre.error == .ok else { throw WalletError.invalid("cannot sign: \(pre.errorMessage)") }
    // Solana, TON and Aptos sign the whole message (pre.data); their pre-image output has a
    // different layout, so the generic dataHash field is not the thing to sign (SPEC §7).
    let digest = [Blockchain.solana, .theOpenNetwork, .aptos].contains(coin.blockchain) ? pre.data : pre.dataHash
    guard let signature = key.sign(digest: digest, curve: coin.curve) else { throw WalletError.crypto("signing failed") }
    let output = TransactionCompiler.compileWithSignatures(
      coinType: coin, txInputData: input,
      signatures: DataVector(data: signature), publicKeys: DataVector(data: key.getPublicKey(coinType: coin).data)
    )
    return output.base64EncodedString()
  }

  /// Bitcoin family: every UTXO input needs its own signature, so Trust Wallet
  /// Core's Bitcoin signer signs here, inside native code. The change address
  /// and the inputs' locking scripts are forced to the wallet's own address, so
  /// the app layer can't redirect the change (SPEC §7).
  static func signBitcoin(_ data: Data, key: PrivateKey, coin: CoinType) throws -> String {
    var input = try BitcoinSigningInput(serializedBytes: data)
    guard input.coinType == coin.rawValue else { throw WalletError.invalid("bitcoin input is for another coin") }
    let own = coin.deriveAddress(privateKey: key)
    input.changeAddress = own
    let script = BitcoinScript.lockScriptForAddress(address: own, coin: coin).data
    for i in input.utxo.indices { input.utxo[i].script = script }
    input.privateKey = [key.data]
    let out: BitcoinSigningOutput = AnySigner.sign(input: input, coin: coin)
    input.privateKey = []
    guard out.error == .ok else { throw WalletError.invalid("cannot sign: \(out.errorMessage)") }
    return try out.serializedData().base64EncodedString()
  }

  /// Open message signing is switched off (9 Nov 2026): signing ANY text or EIP-712 data after one Face ID
  /// is how drainer sites take tokens without a transaction (Permit, Permit2, NFT listings). Every signature
  /// now goes through a function with its own compiled-in rule (signGaslessEvm, signSafe, the dApp ones,
  /// signPolymarket). Kept so older JS keeps compiling; it never opens a key (SPEC §7.7).
  func signMessage(id: String, coin raw: UInt32, message: String, typed: Bool, account: UInt32) throws -> String {
    throw WalletError.invalid("open message signing is turned off: use a dedicated signing function")
  }

  func revealSecret(id: String) throws -> String {
    lock.lock(); defer { lock.unlock() }
    return try withSecrets([id], reason: "Show your secret phrase") { $0[0].words ?? $0[0].keyHex! }
  }

  // MARK: Recovery copy (SPEC §3.2)

  func scanRecovery() throws -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    let n = try recovery.accounts(prefix: "w.").count
    return ["found": n > 0, "walletCount": n]
  }

  func recoveryHasAddress(_ address: String) throws -> Bool {
    lock.lock(); defer { lock.unlock() }
    return try recovery.accounts(prefix: "i.").contains { try AddressIndex.contains(recovery.get($0) ?? "", address) }
  }

  /// Brings wallets back from the recovery copy with the passcode they were
  /// locked with. If a different passcode is set now, `currentPasscode` is
  /// needed to re-lock the restored entries with it.
  func restore(passcode: String, currentPasscode: String?) throws -> [[String: Any]] {
    lock.lock(); defer { lock.unlock() }
    try PasscodeTries.checkAllowed(recovery)
    let cache = KeyCache()
    var opened: [(account: String, records: [Record], env: Envelope.Parsed)] = []
    for account in try recovery.accounts(prefix: "w.") {
      guard let json = try recovery.get(account), let env = try? Envelope.parse(json) else { continue }
      if let data = try? Envelope.open(json, .passcode(passcode), expect: .recovery, cache: cache) {
        opened.append((account, try Self.decodeVault(data), env))
      }
    }
    if opened.isEmpty, try !recovery.accounts(prefix: "w.").isEmpty { PasscodeTries.record(recovery, ok: false) }
    guard !opened.isEmpty else { throw WalletError.passcode("wrong passcode, or nothing to recover") }
    PasscodeTries.record(recovery, ok: true)

    let hasPasscode = try main.get("passcode") != nil
    var lockWith = passcode
    if !hasPasscode {
      if case let .argon2id(m, t, salt) = opened[0].env.kdf { try writePasscode(passcode, recoverySalt: (salt, m, t)) }
    } else if !(try checkPasscode(passcode)) {
      guard let current = currentPasscode, try checkPasscode(current) else {
        throw WalletError.passcode("enter the current passcode to re-lock the recovered wallets")
      }
      lockWith = current
    }

    let existing = Set(try main.accounts(prefix: "w."))
    var restored: [[String: Any]] = []
    for item in opened {
      for r in item.records where !existing.contains("w.\(r.id)") {
        let needsReseal: Bool = {
          guard case let .argon2id(_, _, salt) = item.env.kdf, let meta = try? recoveryMeta() else { return true }
          return lockWith != passcode || salt != meta.salt
        }()
        // Bring back the names, networks and backup state the user had.
        var rec = r
        var keep: Info? = nil
        if let label = readLabel(r.id) {
          rec.name = label.name
          rec.accounts = r.accounts.map { a in label.accounts.first { $0.index == a.index }.map { Info.Account(index: a.index, name: $0.name) } ?? a }
          keep = Info(id: rec.id, name: label.name, kind: rec.kind, secretType: rec.words != nil ? "mnemonic" : "privateKey", coins: label.coins,
                      createdAt: rec.createdAt, backup: label.backup, accounts: rec.accounts, solanaPath: rec.words != nil ? rec.solanaPath : nil)
        }
        restored.append(try store(rec, passcode: lockWith, cache: cache, writeRecovery: needsReseal, keep: keep).info.dict)
      }
    }
    return restored
  }

  func deleteRecovery() throws {
    lock.lock(); defer { lock.unlock() }
    try recovery.deleteAll()
  }

  // MARK: Backups to the user's own cloud (SPEC §3.3)

  func exportBackup(ids: [String], source: Envelope.Source) throws -> String {
    lock.lock(); defer { lock.unlock() }
    guard !ids.isEmpty else { throw WalletError.invalid("choose at least one wallet") }
    return try withSecrets(ids, reason: "Back up your wallet") { try Envelope.seal(.backup, Self.encodeVault($0), source) }
  }

  func importBackup(_ json: String, source: Envelope.Source, passcode: String) throws -> [[String: Any]] {
    lock.lock(); defer { lock.unlock() }
    try requirePasscode(passcode)
    let records = try Self.decodeVault(Envelope.open(json, source, expect: .backup))
    let existing = Set(try main.accounts(prefix: "w."))
    let cache = KeyCache()
    return try records.filter { !existing.contains("w.\($0.id)") }.map { try store($0, passcode: passcode, cache: cache).info.dict }
  }

  // MARK: Backup password (SPEC §3.4)

  /// The backup password's Argon2id key, kept on this phone locked with the app passcode, so the
  /// backup file can be rebuilt whenever wallets change without asking for the password again.
  private struct BackupSetting: Codable { var v: Int; var salt: String; var m: Int; var t: Int; var key: String }
  static let minBackupPasswordLength = 8

  private func backupSetting() throws -> BackupSetting? {
    guard let raw = try main.get("backup") else { return nil }
    guard let b = try? JSONDecoder().decode(BackupSetting.self, from: Data(raw.utf8)) else { throw WalletError.invalid("backup setting is damaged") }
    return b
  }

  func hasBackupPassword() throws -> Bool {
    lock.lock(); defer { lock.unlock() }
    return try main.get("backup") != nil
  }

  /// Sets or replaces the backup password. Backups made with an earlier password keep that password.
  func setBackupPassword(_ password: String, passcode: String) throws {
    lock.lock(); defer { lock.unlock() }
    guard password.count >= Self.minBackupPasswordLength else { throw WalletError.invalid("the backup password needs at least \(Self.minBackupPasswordLength) characters") }
    try requirePasscode(passcode)
    // The backup file opens with this password alone, so whoever sets it can read every wallet. The passcode
    // is typed in the app's own screens; Face ID (the wallet's hardware key, the same check as sending) is
    // asked here as well, so the passcode by itself is not enough (security audit 15 Nov 2026).
    if let first = try main.accounts(prefix: "w.").first {
      _ = try withSecrets([String(first.dropFirst(2))], reason: "Set your backup password") { _ in true }
    }
    let (m, t) = Envelope.defaultArgon2
    let salt = Envelope.random(16)
    var key = try Envelope.argon2id(password, salt: salt, m: m, t: t).withUnsafeBytes { Data($0) }
    defer { key.resetBytes(in: 0..<key.count) }
    let meta = try recoveryMeta()
    let sealed = try Envelope.seal(.recovery, key, .passcode(passcode), salt: Data(base64Encoded: meta.salt)!, argon2: (meta.m, meta.t))
    let b = BackupSetting(v: 1, salt: salt.base64EncodedString(), m: m, t: t, key: sealed)
    try main.set(String(decoding: try JSONEncoder().encode(b), as: UTF8.self), for: "backup")
  }

  /// A backup envelope with every wallet on this phone, locked with the backup password.
  /// Needs only the app passcode (secrets come from the passcode-locked recovery copy, no Face ID).
  func buildBackup(passcode: String) throws -> String {
    lock.lock(); defer { lock.unlock() }
    guard let b = try backupSetting() else { throw WalletError.invalid("set a backup password first") }
    let cache = KeyCache()
    var key: Data
    try PasscodeTries.checkAllowed(recovery)
    do { key = try Envelope.open(b.key, .passcode(passcode), expect: .recovery, cache: cache) } catch {
      PasscodeTries.record(recovery, ok: false)
      throw WalletError.passcode("wrong passcode")
    }
    defer { key.resetBytes(in: 0..<key.count) }
    let records = try main.accounts(prefix: "w.").sorted().map { account -> Record in
      guard let entry = try recovery.get(account) else { throw WalletError.notFound("no recovery entry for \(account)") }
      guard let r = try Self.decodeVault(Envelope.open(entry, .passcode(passcode), expect: .recovery, cache: cache)).first else {
        throw WalletError.crypto("empty recovery entry")
      }
      let info = try load(String(account.dropFirst(2))).info
      var out = Self.withCurrentNames(r, info)
      out.name = info.name
      return out
    }
    guard !records.isEmpty else { throw WalletError.invalid("there are no wallets to back up") }
    return try Envelope.seal(.backup, Self.encodeVault(records), .derived(key), salt: Data(base64Encoded: b.salt)!, argon2: (b.m, b.t))
  }

  // MARK: Logout

  func wipe(keepRecovery: Bool) throws {
    lock.lock(); defer { lock.unlock() }
    try main.deleteAll()
    try WrappingKey.delete()
    if !keepRecovery { try recovery.deleteAll() }
  }

  // MARK: Helpers that never touch stored secrets

  /// Addresses for a phrase the caller already has (import preview, tests).
  static func previewAddresses(words: String, passphrase: String?, coins: [UInt32], account: UInt32, solanaPath: String) throws -> [[String: Any]] {
    try previewAccounts(words: words, passphrase: passphrase, coins: coins, from: account, count: 1, solanaPath: solanaPath)[0]["addresses"] as! [[String: Any]]
  }

  /// Addresses of `count` accounts from `from`, for finding used accounts before an import.
  static func previewAccounts(words: String, passphrase: String?, coins: [UInt32], from: UInt32, count: Int, solanaPath: String) throws -> [[String: Any]] {
    guard solanaPaths.contains(solanaPath) else { throw WalletError.invalid("solanaPath must be phantom or trust") }
    guard count >= 1, count <= 100, UInt64(from) + UInt64(count) <= 0x8000_0000 else { throw WalletError.invalid("bad account range") }
    let normalized = words.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard let hd = HDWallet(mnemonic: normalized, passphrase: passphrase ?? "") else { throw WalletError.invalid("this secret phrase is not valid") }
    let list = coins.isEmpty ? CoinType.allCases : coins.compactMap { CoinType(rawValue: $0) }
    return try (0..<UInt32(count)).map { n in
      let account = from + n
      return ["account": account, "addresses": try list.map {
        ["coin": $0.rawValue, "address": try address(hd, $0, account, solanaPath), "derivationPath": try accountPath($0, account, solanaPath)]
      }]
    }
  }

  /// SHA-256 of an envelope's plaintext, for cross-platform test vectors.
  static func envelopeDigest(_ json: String, source: Envelope.Source) throws -> String {
    SHA256.hash(data: try Envelope.open(json, source)).map { String(format: "%02x", $0) }.joined()
  }
}

// MARK: - Address index (SPEC §5)

enum AddressIndex {
  static func normalise(_ address: String) -> String {
    let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
    if a.lowercased().hasPrefix("0x") || a == a.lowercased() || a == a.uppercased() { return a.lowercased() }
    return a
  }

  private static func hash(_ salt: Data, _ address: String) -> String {
    SHA256.hash(data: salt + Data(normalise(address).utf8)).map { String(format: "%02x", $0) }.joined()
  }

  static func build(_ addresses: [String]) -> String {
    let salt = Envelope.random(16)
    let hashes = Array(Set(addresses.map { hash(salt, $0) })).sorted()
    let json: [String: Any] = ["v": 1, "salt": salt.base64EncodedString(), "hashes": hashes]
    return String(decoding: try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), as: UTF8.self)
  }

  static func contains(_ indexJson: String, _ address: String) -> Bool {
    guard !address.trimmingCharacters(in: .whitespaces).isEmpty,
          let obj = try? JSONSerialization.jsonObject(with: Data(indexJson.utf8)) as? [String: Any],
          (obj["v"] as? NSNumber)?.intValue == 1, let s = obj["salt"] as? String, let salt = Data(base64Encoded: s),
          let hashes = obj["hashes"] as? [String] else { return false }
    return hashes.contains(hash(salt, address))
  }
}
