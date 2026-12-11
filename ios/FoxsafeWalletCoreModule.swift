import ExpoModulesCore
import WalletCore

final class WalletException: GenericException<String> {
  override var reason: String { param }
}

/// Runs a store call and turns its errors into JavaScript errors with a
/// stable code prefix (ENVELOPE_AUTH, PASSCODE, INVALID …).
private func run<T>(_ body: () throws -> T) throws -> T {
  do { return try body() } catch let e as WalletError { throw WalletException(e.description) }
}

struct CreateWalletOptions: Record {
  @Field var name: String = ""
  @Field var kind: String = "multi"
  @Field var coin: Int? = nil
  @Field var wordCount: Int = 12
  @Field var coins: [Int]? = nil
  @Field var passcode: String = ""
}

struct ImportMnemonicOptions: Record {
  @Field var name: String = ""
  @Field var words: String = ""
  @Field var passphrase: String? = nil
  @Field var kind: String = "multi"
  @Field var coin: Int? = nil
  @Field var coins: [Int]? = nil
  @Field var solanaPath: String = "phantom"
  @Field var accounts: Int = 1
  @Field var passcode: String = ""
}

struct ImportPrivateKeyOptions: Record {
  @Field var name: String = ""
  @Field var privateKey: String = ""
  @Field var coin: Int = 0
  @Field var passcode: String = ""
}

/// { type: 'password', password } or { type: 'prf', prf: base64 }
struct LockOptions: Record {
  @Field var type: String = ""
  @Field var password: String? = nil
  @Field var prf: String? = nil

  func source() throws -> Envelope.Source {
    switch type {
    case "password":
      guard let password, password.count >= 8 else { throw WalletError.passcode("backup password needs at least 8 characters") }
      return .passcode(password)
    case "prf":
      guard let prf, let data = Data(base64Encoded: prf) else { throw WalletError.invalid("bad passkey output") }
      return .prf(data)
    default:
      throw WalletError.invalid("lock type must be password or prf")
    }
  }
}

/// Test-vector helper input: { passcode } | { prfHex } | { keyHex }
struct VectorSecret: Record {
  @Field var passcode: String? = nil
  @Field var prfHex: String? = nil
  @Field var keyHex: String? = nil

  func source() throws -> Envelope.Source {
    if let passcode { return .passcode(passcode) }
    if let prfHex, let d = Data(hexString: prfHex) { return .prf(d) }
    if let keyHex, let d = Data(hexString: keyHex) { return .key(d) }
    throw WalletError.invalid("no secret given")
  }
}

private func u32(_ v: Int) throws -> UInt32 {
  guard let c = UInt32(exactly: v), CoinType(rawValue: c) != nil else { throw WalletError.invalid("unsupported coin \(v)") }
  return c
}

/// HD account index; missing means account 0.
private func idx(_ v: Int?) throws -> UInt32 {
  guard let v else { return 0 }
  guard v >= 0, v <= 0x7fff_ffff else { throw WalletError.invalid("bad account index") }
  return UInt32(v)
}

public class FoxsafeWalletCoreModule: Module {
  private let store = WalletStore.shared

  public func definition() -> ModuleDefinition {
    Name("FoxsafeWalletCore")

    OnCreate { WalletStore.shared.prepareFirstLaunch() }

    // Plain checks (no secrets)
    Function("isHardwareBacked") { WrappingKey.isHardwareBacked }
    Function("validateMnemonic") { (words: String) -> Bool in
      Mnemonic.isValid(mnemonic: words.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }
    Function("validateAddress") { (address: String, coin: Int) -> Bool in
      guard let c = UInt32(exactly: coin), let type = CoinType(rawValue: c) else { return false }
      return AnyAddress.isValid(string: address, coin: type)
    }

    // Passcode
    AsyncFunction("hasPasscode") { try run { try self.store.hasPasscode() } }
    AsyncFunction("setPasscode") { (p: String) in try run { try self.store.setPasscode(p) } }
    AsyncFunction("verifyPasscode") { (p: String) in try run { try self.store.verifyPasscode(p) } }
    AsyncFunction("changePasscode") { (old: String, new: String) in try run { try self.store.changePasscode(old: old, new: new) } }

    // Wallets
    AsyncFunction("createWallet") { (o: CreateWalletOptions) in
      try run {
        try self.store.createWallet(name: o.name, kind: o.kind, coin: try o.coin.map(u32), wordCount: o.wordCount,
                                    coins: try o.coins?.map(u32), passcode: o.passcode)
      }
    }
    AsyncFunction("importMnemonic") { (o: ImportMnemonicOptions) in
      try run {
        try self.store.importMnemonic(name: o.name, words: o.words, passphrase: o.passphrase, kind: o.kind,
                                      coin: try o.coin.map(u32), coins: try o.coins?.map(u32), solanaPath: o.solanaPath,
                                      accountCount: o.accounts, passcode: o.passcode)
      }
    }
    AsyncFunction("importPrivateKey") { (o: ImportPrivateKeyOptions) in
      try run { try self.store.importPrivateKey(name: o.name, privateKey: o.privateKey, coin: try u32(o.coin), passcode: o.passcode) }
    }
    AsyncFunction("listWallets") { try run { try self.store.list() } }
    AsyncFunction("renameWallet") { (id: String, name: String) in
      try run { try self.store.update(id: id) { $0.name = name } }
    }
    AsyncFunction("setCoins") { (id: String, coins: [Int]) in
      try run { try self.store.setCoins(id: id, coins: try coins.map(u32)) }
    }
    AsyncFunction("setSolanaPath") { (id: String, solanaPath: String, passcode: String) in
      try run { try self.store.setSolanaPath(id: id, solanaPath: solanaPath, passcode: passcode) }
    }
    AsyncFunction("deleteWallet") { (id: String, passcode: String) in try run { try self.store.delete(id: id, passcode: passcode) } }
    AsyncFunction("deleteWalletWithBiometrics") { (id: String, reason: String) in try run { try self.store.deleteWithBiometrics(id: id, reason: reason) } }
    AsyncFunction("getAddresses") { (id: String, coins: [Int], account: Int?) in
      try run { try self.store.addresses(id: id, coins: try coins.map(u32), account: try idx(account)) }
    }
    AsyncFunction("addAccount") { (id: String, name: String?, passcode: String) in
      try run { try self.store.addAccount(id: id, name: name, passcode: passcode) }
    }
    AsyncFunction("removeAccount") { (id: String, index: Int, passcode: String) in
      try run { try self.store.removeAccount(id: id, index: try idx(index), passcode: passcode) }
    }
    AsyncFunction("renameAccount") { (id: String, index: Int, name: String) in
      try run { try self.store.renameAccount(id: id, index: try idx(index), name: name) }
    }
    AsyncFunction("markBackedUp") { (id: String, method: String) in
      try run {
        try self.store.update(id: id) { info in
          switch method {
          case "manual": info.backup.manual = true
          case "cloud": info.backup.cloud = true
          default: throw WalletError.invalid("method must be manual or cloud")
          }
        }
      }
    }

    // Signing and showing the phrase (ask for Face ID / passcode on device)
    AsyncFunction("signTransaction") { (id: String, coin: Int, input: String, account: Int?, hint: String?) in
      try run { try self.store.signTransaction(id: id, coin: try u32(coin), inputBase64: input, account: try idx(account), hint: hint) }
    }
    // Marker: every send is shown on the secure send screen before Face ID (SPEC §7.13). `hint` = {lang?, to?}.
    Function("confirmsSends") { () -> Bool in true }
    #if DEBUG
      // Development builds only: lets the self-test sign without the screen. Release builds have no such switch.
      Function("skipSendScreenForTests") { (skip: Bool) in SecureSendScreen.skipForTests = skip }
    #endif
    // Marker: this build's signTransactions also allows up to two energy payments (≤ 0.5 TRX each).
    Function("signsTronEnergyPayments") { () -> Bool in true }
    AsyncFunction("signTransactions") { (id: String, coin: Int, inputs: [String], account: Int?, hint: String?) in
      try run { try self.store.signTransactions(id: id, coin: try u32(coin), inputsBase64: inputs, account: try idx(account), hint: hint) }
    }
    // Vault payouts, one Face ID (SPEC §7.10). `vaultAddress` is empty when this build has no Vault.
    Function("vaultAddress") { () -> String in WalletStore.VaultPolicy.vault }
    AsyncFunction("signVaultRound") { (id: String, coin: Int, inputs: [String], account: Int?) in
      try run { try self.store.signVaultRound(id: id, coin: try u32(coin), inputsBase64: inputs, account: try idx(account)) }
    }
    AsyncFunction("signCosmos") { (id: String, coin: Int, input: String, account: Int?) in
      try run { try self.store.signCosmos(id: id, coin: try u32(coin), inputBase64: input, account: try idx(account)) }
    }
    AsyncFunction("signNetwork") { (id: String, coin: Int, input: String, account: Int?) in
      try run { try self.store.signNetwork(id: id, coin: try u32(coin), inputBase64: input, account: try idx(account)) }
    }
    // The tokens this build takes an EVM network fee in (chain id → contracts). Compiled, read-only.
    Function("gaslessEvmFeeTokens") { () -> [String: [String]] in WalletStore.EvmFeePolicy.feeTokens }
    AsyncFunction("signGaslessEvm") { (id: String, coin: Int, typedData: String, request: String, account: Int?) in
      try run { try self.store.signGaslessEvm(id: id, coin: try u32(coin), typedData: typedData, request: request, account: try idx(account)) }
    }
    AsyncFunction("signSafe") { (id: String, coin: Int, typedData: String, request: String, account: Int?) in
      try run { try self.store.signSafe(id: id, coin: try u32(coin), typedData: typedData, request: request, account: try idx(account)) }
    }
    // Polymarket (SPEC §7.11). `polymarketBuilderCode` is empty until Foxsafe's builder code is compiled in.
    Function("polymarketBuilderCode") { () -> String in WalletStore.PolymarketPolicy.builderCode }
    AsyncFunction("signPolymarket") { (id: String, coin: Int, typedData: String, request: String, account: Int?) in
      try run { try self.store.signPolymarket(id: id, coin: try u32(coin), typedData: typedData, request: request, account: try idx(account)) }
    }
    AsyncFunction("signDappMessage") { (id: String, coin: Int, messageHex: String, request: String, account: Int?) in
      try run { try self.store.signDappMessage(id: id, coin: try u32(coin), messageHex: messageHex, request: request, account: try idx(account)) }
    }
    AsyncFunction("signDappTypedData") { (id: String, coin: Int, typedData: String, request: String, account: Int?) in
      try run { try self.store.signDappTypedData(id: id, coin: try u32(coin), typedData: typedData, request: request, account: try idx(account)) }
    }
    AsyncFunction("signDappEvm") { (id: String, coin: Int, input: String, request: String, account: Int?) in
      try run { try self.store.signDappEvm(id: id, coin: try u32(coin), inputBase64: input, request: request, account: try idx(account)) }
    }
    AsyncFunction("signDappSolana") { (id: String, kind: String, payload: String, request: String, account: Int?) in
      try run { try self.store.signDappSolana(id: id, kind: kind, payloadBase64: payload, request: request, account: try idx(account)) }
    }
    AsyncFunction("signDappTron") { (id: String, rawDataHex: String, request: String, account: Int?) in
      try run { try self.store.signDappTron(id: id, rawDataHex: rawDataHex, request: request, account: try idx(account)) }
    }
    // AI agent connect proof (SPEC §7.14, build 23): the native code builds the text; the app passes only the pairing id.
    AsyncFunction("signAgentProof") { (id: String, coin: Int, pairingId: String, account: Int?) in
      try run { try self.store.signAgentProof(id: id, coin: try u32(coin), pairingId: pairingId, account: try idx(account)) }
    }
    AsyncFunction("signTronMultisig") { (id: String, rawDataHex: String, request: String, account: Int?) in
      try run { try self.store.signTronMultisig(id: id, rawDataHex: rawDataHex, request: request, account: try idx(account)) }
    }
    AsyncFunction("signGaslessSolana") { (id: String, message: String, request: String, account: Int?) in
      try run { try self.store.signGaslessSolana(id: id, messageBase64: message, request: request, account: try idx(account)) }
    }

    // PAX Gold on Solana: one fully checked swap, one Face ID (GoldSwap.swift).
    AsyncFunction("signGoldSwapSolana") { (id: String, message: String, request: String, account: Int?) in
      try run { try self.store.signGoldSwapSolana(id: id, messageBase64: message, request: request, account: try idx(account)) }
    }
    // The rule's verdict on a message, with no screen, no Face ID and no key (the app's pre-check; the self-test).
    Function("goldSwapCheck") { (message: String, request: String) -> String in
      WalletStore.goldSwapCheck(messageBase64: message, request: request)
    }
    // The compiled gold rule, for the app's gate and its own pre-check: which table, which limits, which price.
    Function("goldSwapRule") { () -> [String: Any] in
      ["version": 1, "table": GoldSwap.foxTable, "tableHash": GoldSwap.entriesHash, "tableHashNow": GoldSwap.entriesHashNow(),
       "builtPrice": Int(GoldSwap.builtPrice), "hardCeiling": Int(GoldSwap.hardCeiling), "buyMax": String(GoldSwap.labsBuyMax), "saleMax": String(GoldSwap.saleMax),
       "slippageMax": Int(GoldSwap.slippageMax), "placeholderKey": GoldSwap.placeholderKey, "placeholderAccount": GoldSwap.placeholderAccount,
       // This phone's own derivation of two token accounts of Foxsafe's fee wallet (classic Token, Token-2022), for the self-test.
       "derivedClassic": WalletStore.goldSwapAccount(GoldSwap.feeWallet, GoldSwap.usdc) ?? "", "derivedToken2022": WalletStore.goldSwapAccount(GoldSwap.feeWallet, GoldSwap.paxg) ?? ""]
    }
    AsyncFunction("signMessage") { (id: String, coin: Int, message: String, account: Int?) in
      try run { try self.store.signMessage(id: id, coin: try u32(coin), message: message, typed: false, account: try idx(account)) }
    }
    AsyncFunction("signTypedData") { (id: String, coin: Int, json: String, account: Int?) in
      try run { try self.store.signMessage(id: id, coin: try u32(coin), message: json, typed: true, account: try idx(account)) }
    }
    AsyncFunction("revealSecret") { (id: String) in try run { try self.store.revealSecret(id: id) } }

    // On-phone recovery
    AsyncFunction("scanRecovery") { try run { try self.store.scanRecovery() } }
    AsyncFunction("recoveryHasAddress") { (address: String) in try run { try self.store.recoveryHasAddress(address) } }
    AsyncFunction("restoreFromRecovery") { (passcode: String, currentPasscode: String?) in
      try run { try self.store.restore(passcode: passcode, currentPasscode: currentPasscode) }
    }
    AsyncFunction("deleteRecovery") { try run { try self.store.deleteRecovery() } }

    // Backups
    AsyncFunction("exportBackup") { (ids: [String], lock: LockOptions) in
      try run { try self.store.exportBackup(ids: ids, source: try lock.source()) }
    }
    AsyncFunction("importBackup") { (envelope: String, lock: LockOptions, passcode: String) in
      try run { try self.store.importBackup(envelope, source: try lock.source(), passcode: passcode) }
    }

    // Backup password: the backup file is rebuilt with it whenever wallets change (SPEC §3.4)
    AsyncFunction("hasBackupPassword") { try run { try self.store.hasBackupPassword() } }
    AsyncFunction("setBackupPassword") { (password: String, passcode: String) in
      try run { try self.store.setBackupPassword(password, passcode: passcode) }
    }
    AsyncFunction("buildBackup") { (passcode: String) in try run { try self.store.buildBackup(passcode: passcode) } }

    // Logout
    // iCloud backup (iOS): the encrypted backup file in the user's own iCloud Drive (SPEC §3.4)
    Function("cloudAvailable") { CloudBackup.available() }
    AsyncFunction("cloudWrite") { (container: String, name: String, content: String) in
      try run { try CloudBackup.write(container: container, name: name, content: content) }
    }
    AsyncFunction("cloudRead") { (container: String, name: String, timeoutSeconds: Double) in
      try run { try CloudBackup.read(container: container, name: name, timeout: min(max(timeoutSeconds, 5), 60)) }
    }

    // Opening the app with Face ID / Touch ID (never used for wallet keys)
    Function("unlockStatus") { AppUnlock.status() }
    AsyncFunction("enableUnlock") { (passcode: String, reason: String) in
      try run {
        guard try self.store.verifyPasscode(passcode) else { throw WalletError.passcode("wrong passcode") }
        return try AppUnlock.enable(reason: reason)
      }
    }
    AsyncFunction("unlockWithBiometrics") { (reason: String) in try run { try AppUnlock.unlock(reason: reason) } }
    AsyncFunction("disableUnlock") { AppUnlock.disable() }

    AsyncFunction("wipe") { (keepRecovery: Bool) in
      try run {
        AppUnlock.disable()
        try self.store.wipe(keepRecovery: keepRecovery)
      }
    }

    // Helpers that never read stored secrets
    AsyncFunction("previewAddresses") { (words: String, passphrase: String?, coins: [Int], account: Int?, solanaPath: String?) in
      try run {
        try WalletStore.previewAddresses(words: words, passphrase: passphrase, coins: try coins.map(u32), account: try idx(account),
                                         solanaPath: solanaPath ?? "phantom")
      }
    }
    AsyncFunction("previewAccounts") { (words: String, passphrase: String?, coins: [Int], from: Int, count: Int, solanaPath: String) in
      try run {
        try WalletStore.previewAccounts(words: words, passphrase: passphrase, coins: try coins.map(u32), from: try idx(from), count: count,
                                        solanaPath: solanaPath)
      }
    }
    AsyncFunction("envelopeDigest") { (json: String, secret: VectorSecret) in
      try run { try WalletStore.envelopeDigest(json, source: try secret.source()) }
    }
  }
}
