import Foundation
import WalletCore

/// PAX Gold on Solana: the rule for ONE swap between a stablecoin and PAX Gold through Jupiter, paid for by the
/// paymaster (no SOL). Compiled in on purpose: an app update can't change it, only a store build can.
///
/// The message must be exactly this (v0, three signers: fee payer, user read-only, a one-time helper key D
/// read-only), nothing else, in this order:
///   1 compute limit · 2 compute price · 3 (first time only) create the user's receive account ·
///   4 create D's own pay-token account · 5 move the amount from the user to D's account ·
///   6 Jupiter `shared_accounts_route`, signed for by D (never by the user) ·
///   7 a self-transfer on the user's receive account that fails unless at least the minimum arrived ·
///   8 Foxsafe's fee, in the stablecoin, to Foxsafe's compiled fee account · 9 close D's account.
/// So the user's signature never reaches Jupiter: only the shown amount and the shown fee can leave the wallet.
/// The app sends the message with two placeholders where D and D's account go; they are written in here, after
/// Face ID, from a key made on the spot and wiped at once. Twin: GoldSwap.kt. Both are tested on the same vectors.
enum GoldSwap {
  // MARK: Compiled tables

  static let tokenProgram = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
  static let token2022Program = "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb"
  static let ataProgram = "ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL"
  static let systemProgram = "11111111111111111111111111111111"
  static let computeBudgetProgram = "ComputeBudget111111111111111111111111111111"
  static let jupiter = "JUP6LkbZbjS1jKKwapdHNy74zcZ3tLUZoi5QNyVTaV4"
  static let feeWallet = "3DvVfRtM2SR49P6zkdA59g78BYsjXtnaKgvaUK1CPMnj"

  /// Foxsafe's frozen address lookup table on Solana mainnet (frozen 5 Dec 2026) and its 31 entries, in order.
  /// Native reads indexes into THIS table from this copy; an index into any other table is unreadable here.
  static let foxTable = "FkUckHcvYBwbLivbCQYLmTfFkPxfmEiwqCBDwbjL9k18"
  static let entries: [String] = [
    "11111111111111111111111111111111", // 0 System program
    "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v", // 1 USDC mint
    "Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB", // 2 USDT mint
    "5GgRAEmv8ZxF2PR5hY72Qs5x1bnQ6UK2RbTPoqJ3wSwW", // 3 PAX Gold mint
    "D8cy77BBepLMngZx6ZukaTff5hCt1HrWyKk3Hnd9oitf", // 4 Jupiter event authority
    "CWW2RYE8JpimbviVsHRjZwMDtYxP2814AhJFaTUjj6B3", // 5 Foxsafe fee wallet, USDC account
    "Bu4UGJTP96QUwWssKewfQbTorY9ENfPEN3Eea8utHyZb", // 6 Foxsafe fee wallet, USDT account
    "GGztQqQ6pCPaJQnNpXBgELr5cs3WwDakRbh1iEMzjgSJ", // 7 Jupiter authority 0
    "2MFoS3MPtvyQ4Wh4M9pdfPjz6UhVoNbFbGJAskCPCj3h", // 8 Jupiter authority 1
    "BQ72nSv9f3PRyRKCBnHLVrerrv37CYTHm5h3s9VSGQDV", // 9 Jupiter authority 2
    "6U91aKa8pmMxkJwBCfPTmUEfZi6dHe7DcFq2ALvB2tbB", // 10 Jupiter authority 3
    "4xDsmeTWPNjgSVSS1VTfzFq3iHZhp77ffPkAmkZkdu71", // 11 Jupiter authority 4
    "CapuXNQoDviLvU1PxFiizLgPNQCxrsag1uMeyk6zLVps", // 12 Jupiter authority 5
    "9nnLbotNTcUhvbrsA6Mdkx45Sm82G35zo28AqUvjExn8", // 13 Jupiter authority 6
    "6LXutJvKUw8Q5ue2gCgKHQdAN4suWW8awzFVC6XCguFx", // 14 Jupiter authority 7
    "DVCeozFGbe6ew3eWTnZByjHeYqTq1cvbrB7JJhkLxaRJ", // 15 Jupiter authority 0, USDC account
    "JSvtokJbtGsYhneKomFBjnJh4djEQLdHV2kAeS43bBZ", // 16 Jupiter authority 1, USDC account
    "7u7cD7NxcZEuzRCBaYo8uVpotRdqZwez47vvuwzCov43", // 17 Jupiter authority 2, USDC account
    "59v2cSbCsnyaWymLnsq6TWzE6cEN5KJYNTBNrcP4smRH", // 18 Jupiter authority 3, USDC account
    "m3BrPbv2TFmZZTPpyB9NgsCXqGNujpXvzvGqj8ksars", // 19 Jupiter authority 4, USDC account
    "Gjmjory7TWKJXD2Jc6hKzAG991wWutFhtbXudzJqgx3p", // 20 Jupiter authority 5, USDC account
    "EXrqY7jLTLp83H38L8Zw3GvGkk1KoQbYTckPGBghwD8X", // 21 Jupiter authority 6, USDC account
    "G4CD7aqqZZ6QKCNHrc1MPdS9Aw8BWmQ5ZkDd54W6mAEG", // 22 Jupiter authority 7, USDC account
    "HkphEpUqnFBxBuCPEq5j1HA9L8EwmsmRT6UcFKziptM1", // 23 Jupiter authority 0, USDT account
    "F3Hej7eXZMWTr141APvCiNM7ZUn22cD9b1p8EcfFH8vn", // 24 Jupiter authority 1, USDT account
    "6pXVFSACE5BND2C3ibGRWMG1fNtV7hfynWrfNKtCXhN3", // 25 Jupiter authority 2, USDT account
    "4mdQgodP1CZsx6fZEQWesU7BtPpGdYn69gCCGYAEYqUj", // 26 Jupiter authority 3, USDT account
    "2mnz3h22QcUCyvpyJP6nQU8RWo7yox7k4WQNa5JqHGeT", // 27 Jupiter authority 4, USDT account
    "GQuvMWcBF1M2wgh2sbxkonq7FtBc6UNurtHjREMRAL1x", // 28 Jupiter authority 5, USDT account
    "HTm4PDMyKh6Wv7GQpvTpdWxYr2QT9Q8WYjnFewf4x8Ev", // 29 Jupiter authority 6, USDT account
    "52ASTPfF9PZ8sH4Vqd7k5Vug88RLByLnKEjWo5Xgtc5D", // 30 Jupiter authority 7, USDT account
  ]
  /// sha256 of the 31 keys (32 bytes each, in this order). `entriesHashNow()` must equal it (self-test).
  static let entriesHash = "4d392da9b6b1c85dff9c4d06b96947f7d5c697113096812e61b9de40f645b5d7"
  static func entriesHashNow() -> String {
    var all = Data()
    for e in entries { all += Base58.decodeNoCheck(string: e) ?? Data() }
    return Hash.sha256(data: all).hexString
  }

  static let usdc = entries[1], usdt = entries[2], paxg = entries[3], eventAuthority = entries[4]
  static func feeAccount(_ stable: String) -> String { stable == usdc ? entries[5] : entries[6] }
  static func authority(_ id: Int) -> String { entries[7 + id] }
  static func authorityAccount(_ id: Int, _ stable: String) -> String { entries[(stable == usdc ? 15 : 23) + id] }

  /// Where the one-time helper key and its account go. Two 32-byte constants valid nowhere else.
  static let placeholderKey = "9WNiFJxxjCt1qDsqLEXSjurp4Bcmp7eTzPcJq6P7dYwi"
  static let placeholderAccount = "7mhUz34gBUfuEm2LBR5dxw1Yd2KSf6qreVukbFuuQXp2"

  static let sharedAccountsRoute: [UInt8] = [0xc1, 0x20, 0x9b, 0x33, 0x41, 0xd6, 0x9c, 0x81]

  // Limits (the founder's, 5 Dec 2026).
  static let slippageMax: UInt64 = 300 // basis points
  static let computeLimitMax: UInt64 = 1_400_000
  static let computePriceMax: UInt64 = 10_000_000
  /// Foxsafe's fee: at most 0.5% of the stablecoin side plus 5 whole tokens.
  static let feeDivisor: UInt64 = 200
  static let feeFlat: UInt64 = 5_000_000
  /// The gold price in dollars per ounce when this app was built. Changes only with a store build.
  static let builtPrice: UInt64 = 3770
  static let hardCeiling: UInt64 = 8000 // dollars per ounce, buys
  static let labsBuyMax: UInt64 = 1_000_000_000 // 1,000 stablecoin
  static let saleMax: UInt64 = 270_000 // 0.27 oz per sale

  struct Refused: Error { let why: String }

  /// What the bytes say, after every check passed.
  struct Checked {
    let buy: Bool
    /// The receive account is created in this message (a first buy, or a first sale to this stablecoin).
    let first: Bool
    let stable: String
    let user: String
    let feePayer: String
    /// Leaves the user's pay account into the swap.
    let amount: UInt64
    /// The least that must arrive, or the whole message fails.
    let minimum: UInt64
    let fee: UInt64
    /// 0 = plain; 1 = the price is 25% away from the usual one; 2 = a sale below a quarter of it.
    let level: Int
    /// Byte offsets of the two placeholders inside the message.
    let keyOffset: Int
    let accountOffset: Int
    let payMint: String
  }

  private static func le64(_ d: [UInt8], _ at: Int) -> UInt64 {
    var v: UInt64 = 0
    for n in 0..<8 { v |= UInt64(d[at + n]) << (8 * UInt64(n)) }
    return v
  }
  private static func le32(_ d: [UInt8], _ at: Int) -> UInt64 {
    var v: UInt64 = 0
    for n in 0..<4 { v |= UInt64(d[at + n]) << (8 * UInt64(n)) }
    return v
  }
  /// a × x > b × y, exactly (128 bits).
  private static func over(_ a: UInt64, _ x: UInt64, _ b: UInt64, _ y: UInt64) -> Bool {
    let l = a.multipliedFullWidth(by: x), r = b.multipliedFullWidth(by: y)
    return l.high != r.high ? l.high > r.high : l.low > r.low
  }
  private static func programOf(_ mint: String) -> String { mint == paxg ? token2022Program : tokenProgram }

  /// Length of a Jupiter step's fields after its kind byte, or nil to refuse. The allow-list of pools: numbers from
  /// Jupiter's on-chain interface of 5 Dec 2026, each compiled only from real answer bytes.
  private static func stepFields(_ d: [UInt8], _ kind: UInt8, _ o: Int) -> Int? {
    switch kind {
    case 38, 40, 156: return 0 // MeteoraDlmm, RaydiumClmmV2, ByrealDynamicV3
    case 47: return o + 1 < d.count && d[o] <= 1 && d[o + 1] == 0 ? 2 : nil // WhirlpoolSwapV2: a_to_b, no extra-accounts info
    case 161: return o < d.count && d[o] <= 1 ? 5 : nil // Deriverse: side, instr_id
    case 210: return o + 4 <= d.count && le32(d, o) == 0 ? 4 : nil // MeteoraDlmmPro: the empty list only
    default: return nil
    }
  }

  /// Every check of the rule, on the message as the app sends it (placeholders still in). Throws `Refused`.
  /// `ata(owner, mint)` = the owner's derived token account for the mint, under the mint's own token program.
  /// `direction`, `stable` and `balanceBefore` come from the app and are not trusted: the first two must agree with
  /// the bytes; a `balanceBefore` that is too low only weakens the arrival check, never the amounts leaving.
  static func check(_ b: [UInt8], direction: String?, stable wantStable: String?, balanceBefore: String?,
                    ata: (String, String) -> String?) throws -> Checked {
    func no(_ why: String) -> Refused { Refused(why: why) }
    var i = 0
    func rd(_ n: Int) throws -> [UInt8] {
      guard n >= 0, i + n <= b.count else { throw no("unreadable") }
      defer { i += n }
      return Array(b[i..<(i + n)])
    }
    func c16() throws -> Int {
      var v = 0, sh = 0
      while true {
        let x = Int(try rd(1)[0])
        v |= (x & 0x7f) << sh
        if x & 0x80 == 0 {
          if sh > 0 && x == 0 { throw no("a count written longer than needed") }
          return v
        }
        sh += 7
        if sh > 14 { throw no("unreadable") }
      }
    }
    guard try rd(1)[0] == 0x80 else { throw no("not a v0 message") }
    let hdr = try rd(3).map { Int($0) }
    let n = try c16()
    let keysAt = i
    var keys: [String] = []
    for _ in 0..<n { keys.append(Base58.encodeNoCheck(data: Data(try rd(32)))) }
    _ = try rd(32) // blockhash
    struct Ix { let p: Int; let acc: [Int]; let data: [UInt8] }
    var ixs: [Ix] = []
    for _ in 0..<(try c16()) {
      let p = Int(try rd(1)[0])
      let acc = try rd(try c16()).map { Int($0) }
      let data = try rd(try c16())
      ixs.append(Ix(p: p, acc: acc, data: data))
    }
    struct Table { let t: String; let w: [Int]; let r: [Int] }
    var tables: [Table] = []
    for _ in 0..<(try c16()) {
      let t = Base58.encodeNoCheck(data: Data(try rd(32)))
      let w = try rd(try c16()).map { Int($0) }
      let r = try rd(try c16()).map { Int($0) }
      tables.append(Table(t: t, w: w, r: r))
    }
    guard i == b.count else { throw no("trailing bytes") }

    let fox = tables.filter { $0.t == foxTable }.count
    guard fox <= 1 else { throw no("the Foxsafe table listed twice") }
    guard tables.count <= (fox == 1 ? 4 : 3) else { throw no("too many lookup tables") }
    // Keys loaded from tables, in the chain's order: every table's writable list, then every table's read-only list.
    var resolved: [Int] = []
    for t in tables { for x in t.w { resolved.append(t.t == foxTable ? x : -1) } }
    for t in tables { for x in t.r { resolved.append(t.t == foxTable ? x : -1) } }
    guard !resolved.contains(where: { $0 >= entries.count }) else { throw no("an index beyond the Foxsafe table") }
    let total = keys.count + resolved.count
    guard hdr[0] == 3 else { throw no("not exactly three signers") }
    guard hdr[1] == 2 else { throw no("your key or the helper key is writable") }
    guard keys.count >= 4, hdr[2] <= keys.count - 3 else { throw no("unreadable") }
    for ix in ixs {
      guard ix.p < keys.count else { throw no("a program from a table") }
      guard !ix.acc.contains(where: { $0 >= total }) else { throw no("an index outside its list") }
    }
    let payer = keys[0], user = keys[1], d = keys[2]
    func k(_ a: Int) -> String? {
      if a < keys.count { return keys[a] }
      let e = resolved[a - keys.count]
      return e >= 0 ? entries[e] : nil
    }
    guard !resolved.contains(where: { $0 >= 0 && keys.contains(entries[$0]) }) else { throw no("a key given twice, directly and through the Foxsafe table") }
    func writable(_ a: Int) -> Bool { a < 1 || (a >= 3 && a < keys.count - hdr[2]) }
    guard keys.filter({ $0 == placeholderKey }).count == 1, d == placeholderKey else { throw no("the helper key is not where it must be") }
    guard keys.filter({ $0 == placeholderAccount }).count == 1, let da = keys.firstIndex(of: placeholderAccount), da >= 3, writable(da) else {
      throw no("the helper account is not where it must be")
    }
    guard !tables.contains(where: { $0.t == placeholderKey || $0.t == placeholderAccount }) else { throw no("a placeholder as a table") }
    guard Set(keys).count == keys.count else { throw no("a key appears twice") }
    guard ![user, placeholderKey, feeWallet].contains(payer) else { throw no("the fee payer can't be you, the helper or Foxsafe") }

    // The instruction sequence.
    func P(_ ix: Ix) -> String { keys[ix.p] }
    let names: [String] = ixs.map { ix in
      let p = P(ix), first = ix.data.first
      if p == computeBudgetProgram { return first == 2 ? "limit" : first == 3 ? "price" : "cb?" }
      if p == ataProgram { return "create" }
      if p == jupiter { return "jup" }
      if p == tokenProgram || p == token2022Program { return first == 12 ? "xfer" : first == 26 ? "xfer" : first == 9 ? "close" : "tok?" }
      return "other"
    }
    guard names.filter({ $0 == "jup" }).count == 1, let J = names.firstIndex(of: "jup") else { throw no("not exactly one Jupiter instruction") }
    let jx = ixs[J], jd = jx.data
    guard jd.count >= 8, Array(jd[0..<8]) == sharedAccountsRoute else { throw no("not Jupiter's shared-accounts route") }
    guard jx.acc.count >= 13 else { throw no("Jupiter's account list is too short") }
    var slots: [String] = []
    for a in jx.acc[0..<13] {
      guard let key = k(a) else { throw no("a checked account comes from a table this phone can't read") }
      slots.append(key)
    }
    let src = slots[7], dst = slots[8]
    let buy = (src == usdc || src == usdt) && dst == paxg
    let sell = src == paxg && (dst == usdc || dst == usdt)
    guard buy || sell else { throw no("not a swap between USDC or USDT and PAX Gold") }
    let stable = buy ? src : dst, payMint = src, recvMint = dst
    if let direction, !direction.isEmpty, direction != (buy ? "buy" : "sell") { throw no("the request disagrees with the transaction") }
    if let wantStable, !wantStable.isEmpty, wantStable != (stable == usdc ? "USDC" : "USDT") { throw no("the request disagrees with the transaction") }
    guard let userPay = ata(user, payMint), let userRecv = ata(user, recvMint), let userStable = ata(user, stable) else { throw no("token accounts") }
    let feeAcct = feeAccount(stable)

    let first = names.filter { $0 == "create" }.count == 2
    let want = first ? ["limit", "price", "create", "create", "move", "jup", "check", "fee", "close"] : ["limit", "price", "create", "move", "jup", "check", "fee", "close"]
    var kinds: [String] = []
    for (x, name) in names.enumerated() {
      if name == "xfer" {
        if x < J { kinds.append("move") } else { kinds.append(names[(J + 1)..<x].contains("xfer") ? "fee" : "check") }
      } else { kinds.append(name) }
    }
    guard kinds == want else { throw no("instructions missing, extra, repeated or out of order") }
    func at(_ name: String, _ nth: Int = 0) -> Ix { ixs[kinds.indices.filter { kinds[$0] == name }[nth]] }
    func index(_ name: String, _ nth: Int = 0) -> Int { kinds.indices.filter { kinds[$0] == name }[nth] }
    let limit = at("limit").data, price = at("price").data
    guard limit.count == 5, le32(limit, 1) <= computeLimitMax, price.count == 9, le64(price, 1) <= computePriceMax else { throw no("compute budget") }
    func accs(_ ix: Ix) -> [String?] { ix.acc.map(k) }
    let cR: Ix? = first ? at("create", 0) : nil
    let cD = at("create", first ? 1 : 0)
    for c in [cR, cD].compactMap({ $0 }) { guard c.data == [0] else { throw no("an account creation in the wrong form") } }
    if let cR { guard accs(cR) == [payer, userRecv, user, recvMint, systemProgram, programOf(recvMint)] else { throw no("the receive account is not created as yours") } }
    guard accs(cD) == [payer, placeholderAccount, placeholderKey, payMint, systemProgram, programOf(payMint)] else { throw no("the helper account is not created as the helper's own") }
    /// A token transfer in the only form allowed for the mint; returns its amount.
    func tok(_ ix: Ix, _ mint: String, _ what: String) throws -> UInt64 {
      guard P(ix) == programOf(mint) else { throw no("\(what): wrong token program") }
      let t = ix.data
      if mint == paxg {
        // Token-2022 "transfer with fee", expected fee 0: the chain refuses it if the issuer switches a fee on.
        guard t.count == 19, t[0] == 26, t[1] == 1 else { throw no("\(what): gold moved in the plain form") }
        guard t[10] == 6 else { throw no("\(what): decimals") }
        guard le64(t, 11) == 0 else { throw no("\(what): expected fee not 0") }
        return le64(t, 2)
      }
      guard t.count == 10, t[0] == 12 else { throw no("\(what): transfer form") }
      guard t[9] == 6 else { throw no("\(what): decimals") }
      return le64(t, 1)
    }
    let mv = at("move")
    let A = try tok(mv, payMint, "move")
    guard accs(mv) == [userPay, payMint, placeholderAccount, user] else { throw no("the amount does not go from your account to the helper account") }

    // Jupiter's arguments, read forward exactly as Jupiter reads them (it ignores bytes after its last argument).
    let id = jd.count > 8 ? Int(jd[8]) : 255
    var o = 9
    guard jd.count >= o + 4 else { throw no("Jupiter data too short") }
    let steps = le32(jd, o); o += 4
    guard steps >= 1, steps <= 4 else { throw no("not 1 to 4 pools") }
    for _ in 0..<steps {
      guard o < jd.count, let len = stepFields(jd, jd[o], o + 1), o + 1 + len + 3 <= jd.count else { throw no("a pool this app does not know") }
      o += 1 + len
      guard jd[o] >= 1, jd[o] <= 100 else { throw no("a pool share outside 1 to 100") }
      o += 3
    }
    guard jd.count - o == 19 else { throw no("Jupiter's arguments do not end where they must") }
    let jA = le64(jd, o), Q = le64(jd, o + 8), S = UInt64(jd[o + 16]) | UInt64(jd[o + 17]) << 8, platformFee = jd[o + 18]
    guard id <= 7 else { throw no("unknown Jupiter authority") }
    let auth = authority(id), authAcct = authorityAccount(id, stable)
    let exp = buy
      ? [tokenProgram, auth, placeholderKey, placeholderAccount, authAcct, userRecv, userRecv, stable, paxg, jupiter, token2022Program, eventAuthority, jupiter]
      : [tokenProgram, auth, placeholderKey, placeholderAccount, placeholderAccount, authAcct, userRecv, paxg, stable, jupiter, token2022Program, eventAuthority, jupiter]
    for s in 0..<13 { guard slots[s] == exp[s] else { throw no("Jupiter account \(s) is not the expected one") } }
    guard platformFee == 0 else { throw no("a Jupiter platform fee") }
    guard S <= slippageMax else { throw no("slippage above 3%") }
    guard jA == A else { throw no("the amount moved is not the amount swapped") }
    let forbidden: Set<String> = [user, payer, userPay, entries[5], entries[6], feeWallet]
    for a in jx.acc[13...] { if let key = k(a), forbidden.contains(key) { throw no("your account or Foxsafe's inside the pool list") } }

    // Amounts.
    guard A > 0, Q > 0 else { throw no("zero amount") }
    let M = (10_000 as UInt64).dividingFullWidth(Q.multipliedFullWidth(by: 10_000 - S)).quotient
    guard M > 0 else { throw no("the minimum is zero") }

    // The arrival check.
    let ck = at("check")
    let N = try tok(ck, recvMint, "arrival check")
    guard accs(ck) == [userRecv, recvMint, userRecv, user] else { throw no("the arrival check is not on your own receive account") }
    if first {
      guard N == M else { throw no("the arrival check is not the minimum") }
    } else {
      guard let bb = balanceBefore, !bb.isEmpty, bb.count <= 20, bb.allSatisfy({ $0 >= "0" && $0 <= "9" }), let before = UInt64(bb) else { throw no("the balance before is not a plain number") }
      let sum = before.addingReportingOverflow(M)
      guard !sum.overflow else { throw no("the arrival check overflows") }
      guard N >= sum.partialValue else { throw no("the arrival check is below what must arrive") }
    }

    // Foxsafe's fee.
    let fx = at("fee")
    guard P(fx) == tokenProgram, fx.data.count == 10, fx.data[0] == 12 else { throw no("fee transfer form") }
    guard fx.data[9] == 6 else { throw no("fee: decimals") }
    guard accs(fx) == [userStable, stable, feeAcct, user] else { throw no("the fee does not go from your stablecoin account to Foxsafe's fee account") }
    let F = le64(fx.data, 1)
    let cap = ((buy ? A : Q) / feeDivisor).addingReportingOverflow(feeFlat)
    guard cap.overflow || F <= cap.partialValue else { throw no("the fee is above the limit") }
    if sell { guard M > F else { throw no("nothing is left after the fee") } }

    // The close.
    let cl = at("close")
    guard P(cl) == programOf(payMint), cl.data.count == 1 else { throw no("close form") }
    guard accs(cl) == [placeholderAccount, payer, placeholderKey] else { throw no("the helper account is not closed back to the fee payer by the helper key") }

    // The placeholders appear only where they belong.
    let iD = index("create", first ? 1 : 0), iMove = index("move"), iClose = index("close")
    for (x, ix) in ixs.enumerated() {
      let has = ix.acc.map(k)
      if has.contains(placeholderAccount), ![iD, iMove, J, iClose].contains(x) { throw no("the helper account where it does not belong") }
      if has.contains(placeholderKey), ![iD, J, iClose].contains(x) { throw no("the helper key where it does not belong") }
    }

    // Price (dollars per ounce: both sides have 6 decimals) and size.
    var level = 0
    if buy {
      guard !over(A, 1, hardCeiling, M) else { throw no("the price is above \(hardCeiling) dollars per ounce") }
      guard A <= labsBuyMax else { throw no("above the limit for one buy") }
      if over(A, 100, builtPrice * 125, M) { level = 1 }
    } else {
      guard A <= saleMax else { throw no("above the limit for one sale: sell it in parts") }
      if over(builtPrice, A, M, 4) { level = 2 } else if over(builtPrice * 75, A, M, 100) { level = 1 }
    }
    return Checked(buy: buy, first: first, stable: stable, user: user, feePayer: payer, amount: A, minimum: M, fee: F, level: level,
                   keyOffset: keysAt + 32 * 2, accountOffset: keysAt + 32 * da, payMint: payMint)
  }
}

// MARK: The secure screen (native text only; nothing here comes from the app's JavaScript)

extension GoldSwap {
  /// The screens shown before Face ID, from the checked bytes: one, or two when a sale is below a quarter of the
  /// usual price (the second asks again, on its own, with its own tick and slide).
  static func screens(_ c: Checked, lang: String) -> [SendSummary.Screen] {
    let T = SendScreenText.t
    let symbol = c.stable == usdc ? "USDC" : "USDT"
    func money(_ units: UInt64) -> String { "\(SendSummary.unitsText(String(units), 6)) \(symbol)" }
    func gold(_ units: UInt64) -> String { "\(SendSummary.unitsText(String(units), 6)) oz" }
    // Dollars per ounce: the most a buyer can pay (rounded up), the least a seller can get (rounded down).
    let perOunce = c.buy ? (c.amount / c.minimum + (c.amount % c.minimum == 0 ? 0 : 1)) : c.minimum / c.amount
    let usual = String(builtPrice)
    var lines: [String]
    if c.buy {
      lines = [T("Receive at least {amount} of PAX Gold", lang, ["amount": gold(c.minimum)]),
               T("At most {price} US dollars per ounce", lang, ["price": String(perOunce)]),
               T("Fee: {fee}", lang, ["fee": money(c.fee)]),
               T("Total leaving your wallet: {amount}", lang, ["amount": money(c.amount + c.fee)])]
    } else {
      lines = [T("Fee: {fee}", lang, ["fee": money(c.fee)]),
               T("You keep at least {amount}", lang, ["amount": money(c.minimum - c.fee)]),
               T("At least {price} US dollars per ounce", lang, ["price": String(perOunce)])]
    }
    lines.append(T("PAX Gold's issuer (Paxos) can freeze, move or burn these tokens.", lang, [:]))
    var first = SendSummary.Screen(
      secure: T("Checked by Foxsafe's secure part", lang, [:]),
      title: c.buy ? T("Swap {amount} for gold", lang, ["amount": money(c.amount)]) : T("Sell {amount} of gold", lang, ["amount": gold(c.amount)]),
      network: T("on {network}", lang, ["network": "Solana"]), site: "", toLabel: "", to: "", own: "",
      fee: lines.joined(separator: "\n"), warning: "", tick: "",
      slide: c.buy ? T("Slide to buy", lang, [:]) : T("Slide to sell", lang, [:]), cancel: T("Cancel", lang, [:]), rawTo: "")
    guard c.level > 0 else { return [first] }
    first.warning = T("This price is far from the usual gold price.", lang, [:])
    first.tick = T("I understand: the usual price was about {usual} US dollars per ounce when this app was built.", lang, ["usual": usual])
    guard c.level > 1 else { return [first] }
    var second = first
    second.title = T("Sell far below the gold price?", lang, [:])
    second.fee = ""
    second.warning = T("You would get {price} US dollars per ounce. The usual price was about {usual} when this app was built.", lang, ["price": String(perOunce), "usual": usual])
    second.tick = T("I want to sell at this price anyway.", lang, [:])
    return [first, second]
  }
}
