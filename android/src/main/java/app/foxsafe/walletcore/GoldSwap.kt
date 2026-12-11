package app.foxsafe.walletcore

import wallet.core.jni.Base58
import wallet.core.jni.Hash
import java.math.BigInteger

/**
 * PAX Gold on Solana: the rule for ONE swap between a stablecoin and PAX Gold through Jupiter, paid for by the
 * paymaster (no SOL). Compiled in on purpose: an app update can't change it, only a store build can.
 *
 * The message must be exactly this (v0, three signers: fee payer, user read-only, a one-time helper key D
 * read-only), nothing else, in this order:
 *   1 compute limit · 2 compute price · 3 (first time only) create the user's receive account ·
 *   4 create D's own pay-token account · 5 move the amount from the user to D's account ·
 *   6 Jupiter `shared_accounts_route`, signed for by D (never by the user) ·
 *   7 a self-transfer on the user's receive account that fails unless at least the minimum arrived ·
 *   8 Foxsafe's fee, in the stablecoin, to Foxsafe's compiled fee account · 9 close D's account.
 * So the user's signature never reaches Jupiter: only the shown amount and the shown fee can leave the wallet.
 * The app sends the message with two placeholders where D and D's account go; they are written in after the
 * unlock, from a key made on the spot and wiped at once. Twin: GoldSwap.swift. Both are tested on the same vectors.
 */
object GoldSwap {
  const val TOKEN_PROGRAM = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
  const val TOKEN_2022_PROGRAM = "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb"
  const val ATA_PROGRAM = "ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL"
  const val SYSTEM_PROGRAM = "11111111111111111111111111111111"
  const val COMPUTE_BUDGET_PROGRAM = "ComputeBudget111111111111111111111111111111"
  const val JUPITER = "JUP6LkbZbjS1jKKwapdHNy74zcZ3tLUZoi5QNyVTaV4"
  const val FEE_WALLET = "3DvVfRtM2SR49P6zkdA59g78BYsjXtnaKgvaUK1CPMnj"

  /**
   * Foxsafe's frozen address lookup table on Solana mainnet (frozen 5 Dec 2026) and its 31 entries, in order.
   * Native reads indexes into THIS table from this copy; an index into any other table is unreadable here.
   */
  const val FOX_TABLE = "FkUckHcvYBwbLivbCQYLmTfFkPxfmEiwqCBDwbjL9k18"
  val ENTRIES: List<String> = listOf(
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
  )

  /** sha256 of the 31 keys (32 bytes each, in this order). `entriesHashNow()` must equal it (self-test). */
  const val ENTRIES_HASH = "4d392da9b6b1c85dff9c4d06b96947f7d5c697113096812e61b9de40f645b5d7"
  fun entriesHashNow(): String {
    var all = ByteArray(0)
    for (e in ENTRIES) all += Base58.decodeNoCheck(e) ?: ByteArray(0)
    return Hash.sha256(all).joinToString("") { "%02x".format(it) }
  }

  val USDC = ENTRIES[1]
  val USDT = ENTRIES[2]
  val PAXG = ENTRIES[3]
  val EVENT_AUTHORITY = ENTRIES[4]
  fun feeAccount(stable: String) = if (stable == USDC) ENTRIES[5] else ENTRIES[6]
  fun authority(id: Int) = ENTRIES[7 + id]
  fun authorityAccount(id: Int, stable: String) = ENTRIES[(if (stable == USDC) 15 else 23) + id]

  /** Where the one-time helper key and its account go. Two 32-byte constants valid nowhere else. */
  const val PLACEHOLDER_KEY = "9WNiFJxxjCt1qDsqLEXSjurp4Bcmp7eTzPcJq6P7dYwi"
  const val PLACEHOLDER_ACCOUNT = "7mhUz34gBUfuEm2LBR5dxw1Yd2KSf6qreVukbFuuQXp2"

  private val SHARED_ACCOUNTS_ROUTE = listOf(0xc1, 0x20, 0x9b, 0x33, 0x41, 0xd6, 0x9c, 0x81)

  // Limits (the founder's, 5 Dec 2026).
  const val SLIPPAGE_MAX = 300L // basis points
  const val COMPUTE_LIMIT_MAX = 1_400_000L
  const val COMPUTE_PRICE_MAX = 10_000_000L
  /** Foxsafe's fee: at most 0.5% of the stablecoin side plus 5 whole tokens. */
  const val FEE_DIVISOR = 200L
  const val FEE_FLAT = 5_000_000L
  /** The gold price in dollars per ounce when this app was built. Changes only with a store build. */
  const val BUILT_PRICE = 3770L
  const val HARD_CEILING = 8000L // dollars per ounce, buys
  const val LABS_BUY_MAX = 1_000_000_000L // 1,000 stablecoin
  const val SALE_MAX = 270_000L // 0.27 oz per sale

  class Refused(val why: String) : Exception(why)

  /** What the bytes say, after every check passed. */
  class Checked(
    val buy: Boolean,
    /** The receive account is created in this message (a first buy, or a first sale to this stablecoin). */
    val first: Boolean,
    val stable: String,
    val user: String,
    val feePayer: String,
    /** Leaves the user's pay account into the swap. */
    val amount: BigInteger,
    /** The least that must arrive, or the whole message fails. */
    val minimum: BigInteger,
    val fee: BigInteger,
    /** 0 = plain; 1 = the price is 25% away from the usual one; 2 = a sale below a quarter of it. */
    val level: Int,
    /** Byte offsets of the two placeholders inside the message. */
    val keyOffset: Int,
    val accountOffset: Int,
    val payMint: String,
  )

  private class Ix(val p: Int, val acc: List<Int>, val data: IntArray)
  private class Table(val t: String, val w: List<Int>, val r: List<Int>)

  private fun le(d: IntArray, at: Int, n: Int): BigInteger {
    var v = BigInteger.ZERO
    for (x in 0 until n) v = v.or(BigInteger.valueOf(d[at + x].toLong()).shiftLeft(8 * x))
    return v
  }
  private fun big(n: Long) = BigInteger.valueOf(n)
  private fun programOf(mint: String) = if (mint == PAXG) TOKEN_2022_PROGRAM else TOKEN_PROGRAM

  /**
   * Length of a Jupiter step's fields after its kind byte, or null to refuse. The allow-list of pools: numbers from
   * Jupiter's on-chain interface of 5 Dec 2026, each compiled only from real answer bytes.
   */
  private fun stepFields(d: IntArray, kind: Int, o: Int): Int? = when (kind) {
    38, 40, 156 -> 0 // MeteoraDlmm, RaydiumClmmV2, ByrealDynamicV3
    47 -> if (o + 1 < d.size && d[o] <= 1 && d[o + 1] == 0) 2 else null // WhirlpoolSwapV2: a_to_b, no extra-accounts info
    161 -> if (o < d.size && d[o] <= 1) 5 else null // Deriverse: side, instr_id
    210 -> if (o + 4 <= d.size && le(d, o, 4).signum() == 0) 4 else null // MeteoraDlmmPro: the empty list only
    else -> null
  }

  /**
   * Every check of the rule, on the message as the app sends it (placeholders still in). Throws [Refused].
   * `ata(owner, mint)` = the owner's derived token account for the mint, under the mint's own token program.
   * `direction`, `stable` and `balanceBefore` come from the app and are not trusted: the first two must agree with
   * the bytes; a `balanceBefore` that is too low only weakens the arrival check, never the amounts leaving.
   */
  fun check(message: ByteArray, direction: String?, wantStable: String?, balanceBefore: String?, ata: (String, String) -> String?): Checked {
    fun no(why: String) = Refused(why)
    val b = IntArray(message.size) { message[it].toInt() and 0xff }
    var i = 0
    fun rd(n: Int): IntArray {
      if (n < 0 || i + n > b.size) throw no("unreadable")
      val out = b.copyOfRange(i, i + n)
      i += n
      return out
    }
    fun c16(): Int {
      var v = 0
      var sh = 0
      while (true) {
        val x = rd(1)[0]
        v = v or ((x and 0x7f) shl sh)
        if (x and 0x80 == 0) {
          if (sh > 0 && x == 0) throw no("a count written longer than needed")
          return v
        }
        sh += 7
        if (sh > 14) throw no("unreadable")
      }
    }
    fun key32(): String = Base58.encodeNoCheck(ByteArray(32).also { out -> rd(32).forEachIndexed { x, v -> out[x] = v.toByte() } })
    if (rd(1)[0] != 0x80) throw no("not a v0 message")
    val hdr = rd(3)
    val n = c16()
    val keysAt = i
    val keys = ArrayList<String>()
    repeat(n) { keys.add(key32()) }
    rd(32) // blockhash
    val ixs = ArrayList<Ix>()
    repeat(c16()) {
      val p = rd(1)[0]
      val acc = rd(c16()).toList()
      val data = rd(c16())
      ixs.add(Ix(p, acc, data))
    }
    val tables = ArrayList<Table>()
    repeat(c16()) {
      val t = key32()
      val w = rd(c16()).toList()
      val r = rd(c16()).toList()
      tables.add(Table(t, w, r))
    }
    if (i != b.size) throw no("trailing bytes")

    val fox = tables.count { it.t == FOX_TABLE }
    if (fox > 1) throw no("the Foxsafe table listed twice")
    if (tables.size > (if (fox == 1) 4 else 3)) throw no("too many lookup tables")
    // Keys loaded from tables, in the chain's order: every table's writable list, then every table's read-only list.
    val resolved = ArrayList<Int>()
    for (t in tables) for (x in t.w) resolved.add(if (t.t == FOX_TABLE) x else -1)
    for (t in tables) for (x in t.r) resolved.add(if (t.t == FOX_TABLE) x else -1)
    if (resolved.any { it >= ENTRIES.size }) throw no("an index beyond the Foxsafe table")
    val total = keys.size + resolved.size
    if (hdr[0] != 3) throw no("not exactly three signers")
    if (hdr[1] != 2) throw no("your key or the helper key is writable")
    if (keys.size < 4 || hdr[2] > keys.size - 3) throw no("unreadable")
    for (ix in ixs) {
      if (ix.p >= keys.size) throw no("a program from a table")
      if (ix.acc.any { it >= total }) throw no("an index outside its list")
    }
    val payer = keys[0]
    val user = keys[1]
    val d = keys[2]
    fun k(a: Int): String? {
      if (a < keys.size) return keys[a]
      val e = resolved[a - keys.size]
      return if (e >= 0) ENTRIES[e] else null
    }
    if (resolved.any { it >= 0 && keys.contains(ENTRIES[it]) }) throw no("a key given twice, directly and through the Foxsafe table")
    fun writable(a: Int) = a < 1 || (a >= 3 && a < keys.size - hdr[2])
    if (keys.count { it == PLACEHOLDER_KEY } != 1 || d != PLACEHOLDER_KEY) throw no("the helper key is not where it must be")
    val da = keys.indexOf(PLACEHOLDER_ACCOUNT)
    if (keys.count { it == PLACEHOLDER_ACCOUNT } != 1 || da < 3 || !writable(da)) throw no("the helper account is not where it must be")
    if (tables.any { it.t == PLACEHOLDER_KEY || it.t == PLACEHOLDER_ACCOUNT }) throw no("a placeholder as a table")
    if (keys.toSet().size != keys.size) throw no("a key appears twice")
    if (payer == user || payer == PLACEHOLDER_KEY || payer == FEE_WALLET) throw no("the fee payer can't be you, the helper or Foxsafe")

    // The instruction sequence.
    fun prog(ix: Ix) = keys[ix.p]
    val names = ixs.map { ix ->
      val p = prog(ix)
      val first = ix.data.firstOrNull()
      when (p) {
        COMPUTE_BUDGET_PROGRAM -> if (first == 2) "limit" else if (first == 3) "price" else "cb?"
        ATA_PROGRAM -> "create"
        JUPITER -> "jup"
        TOKEN_PROGRAM, TOKEN_2022_PROGRAM -> if (first == 12 || first == 26) "xfer" else if (first == 9) "close" else "tok?"
        else -> "other"
      }
    }
    if (names.count { it == "jup" } != 1) throw no("not exactly one Jupiter instruction")
    val j = names.indexOf("jup")
    val jx = ixs[j]
    val jd = jx.data
    if (jd.size < 8 || jd.take(8) != SHARED_ACCOUNTS_ROUTE) throw no("not Jupiter's shared-accounts route")
    if (jx.acc.size < 13) throw no("Jupiter's account list is too short")
    val slots = jx.acc.take(13).map { k(it) ?: throw no("a checked account comes from a table this phone can't read") }
    val src = slots[7]
    val dst = slots[8]
    val buy = (src == USDC || src == USDT) && dst == PAXG
    val sell = src == PAXG && (dst == USDC || dst == USDT)
    if (!buy && !sell) throw no("not a swap between USDC or USDT and PAX Gold")
    val stable = if (buy) src else dst
    val payMint = src
    val recvMint = dst
    if (!direction.isNullOrEmpty() && direction != (if (buy) "buy" else "sell")) throw no("the request disagrees with the transaction")
    if (!wantStable.isNullOrEmpty() && wantStable != (if (stable == USDC) "USDC" else "USDT")) throw no("the request disagrees with the transaction")
    val userPay = ata(user, payMint) ?: throw no("token accounts")
    val userRecv = ata(user, recvMint) ?: throw no("token accounts")
    val userStable = ata(user, stable) ?: throw no("token accounts")
    val feeAcct = feeAccount(stable)

    val first = names.count { it == "create" } == 2
    val want = if (first) listOf("limit", "price", "create", "create", "move", "jup", "check", "fee", "close") else listOf("limit", "price", "create", "move", "jup", "check", "fee", "close")
    val kinds = names.mapIndexed { x, name ->
      if (name != "xfer") name else if (x < j) "move" else if (names.subList(j + 1, x).contains("xfer")) "fee" else "check"
    }
    if (kinds != want) throw no("instructions missing, extra, repeated or out of order")
    fun index(name: String, nth: Int = 0) = kinds.indices.filter { kinds[it] == name }[nth]
    fun at(name: String, nth: Int = 0) = ixs[index(name, nth)]
    val limit = at("limit").data
    val price = at("price").data
    if (limit.size != 5 || le(limit, 1, 4) > big(COMPUTE_LIMIT_MAX) || price.size != 9 || le(price, 1, 8) > big(COMPUTE_PRICE_MAX)) throw no("compute budget")
    fun accs(ix: Ix): List<String?> = ix.acc.map { k(it) }
    val cR = if (first) at("create", 0) else null
    val cD = at("create", if (first) 1 else 0)
    for (c in listOfNotNull(cR, cD)) if (c.data.size != 1 || c.data[0] != 0) throw no("an account creation in the wrong form")
    if (cR != null && accs(cR) != listOf(payer, userRecv, user, recvMint, SYSTEM_PROGRAM, programOf(recvMint))) throw no("the receive account is not created as yours")
    if (accs(cD) != listOf(payer, PLACEHOLDER_ACCOUNT, PLACEHOLDER_KEY, payMint, SYSTEM_PROGRAM, programOf(payMint))) throw no("the helper account is not created as the helper's own")
    /** A token transfer in the only form allowed for the mint; returns its amount. */
    fun tok(ix: Ix, mint: String, what: String): BigInteger {
      if (prog(ix) != programOf(mint)) throw no("$what: wrong token program")
      val t = ix.data
      if (mint == PAXG) {
        // Token-2022 "transfer with fee", expected fee 0: the chain refuses it if the issuer switches a fee on.
        if (t.size != 19 || t[0] != 26 || t[1] != 1) throw no("$what: gold moved in the plain form")
        if (t[10] != 6) throw no("$what: decimals")
        if (le(t, 11, 8).signum() != 0) throw no("$what: expected fee not 0")
        return le(t, 2, 8)
      }
      if (t.size != 10 || t[0] != 12) throw no("$what: transfer form")
      if (t[9] != 6) throw no("$what: decimals")
      return le(t, 1, 8)
    }
    val mv = at("move")
    val amount = tok(mv, payMint, "move")
    if (accs(mv) != listOf(userPay, payMint, PLACEHOLDER_ACCOUNT, user)) throw no("the amount does not go from your account to the helper account")

    // Jupiter's arguments, read forward exactly as Jupiter reads them (it ignores bytes after its last argument).
    val id = if (jd.size > 8) jd[8] else 255
    var o = 9
    if (jd.size < o + 4) throw no("Jupiter data too short")
    val steps = le(jd, o, 4).toLong()
    o += 4
    if (steps < 1 || steps > 4) throw no("not 1 to 4 pools")
    repeat(steps.toInt()) {
      if (o >= jd.size) throw no("a pool this app does not know")
      val len = stepFields(jd, jd[o], o + 1) ?: throw no("a pool this app does not know")
      if (o + 1 + len + 3 > jd.size) throw no("a pool this app does not know")
      o += 1 + len
      if (jd[o] < 1 || jd[o] > 100) throw no("a pool share outside 1 to 100")
      o += 3
    }
    if (jd.size - o != 19) throw no("Jupiter's arguments do not end where they must")
    val jA = le(jd, o, 8)
    val quoted = le(jd, o + 8, 8)
    val slippage = le(jd, o + 16, 2).toLong()
    val platformFee = jd[o + 18]
    if (id > 7) throw no("unknown Jupiter authority")
    val auth = authority(id)
    val authAcct = authorityAccount(id, stable)
    val exp = if (buy) listOf(TOKEN_PROGRAM, auth, PLACEHOLDER_KEY, PLACEHOLDER_ACCOUNT, authAcct, userRecv, userRecv, stable, PAXG, JUPITER, TOKEN_2022_PROGRAM, EVENT_AUTHORITY, JUPITER)
    else listOf(TOKEN_PROGRAM, auth, PLACEHOLDER_KEY, PLACEHOLDER_ACCOUNT, PLACEHOLDER_ACCOUNT, authAcct, userRecv, PAXG, stable, JUPITER, TOKEN_2022_PROGRAM, EVENT_AUTHORITY, JUPITER)
    for (s in 0 until 13) if (slots[s] != exp[s]) throw no("Jupiter account $s is not the expected one")
    if (platformFee != 0) throw no("a Jupiter platform fee")
    if (slippage > SLIPPAGE_MAX) throw no("slippage above 3%")
    if (jA != amount) throw no("the amount moved is not the amount swapped")
    val forbidden = setOf(user, payer, userPay, ENTRIES[5], ENTRIES[6], FEE_WALLET)
    for (a in jx.acc.drop(13)) if (k(a)?.let { it in forbidden } == true) throw no("your account or Foxsafe's inside the pool list")

    // Amounts.
    if (amount.signum() == 0 || quoted.signum() == 0) throw no("zero amount")
    val minimum = quoted.multiply(big(10_000 - slippage)).divide(big(10_000))
    if (minimum.signum() == 0) throw no("the minimum is zero")

    // The arrival check.
    val ck = at("check")
    val arrival = tok(ck, recvMint, "arrival check")
    if (accs(ck) != listOf(userRecv, recvMint, userRecv, user)) throw no("the arrival check is not on your own receive account")
    if (first) {
      if (arrival != minimum) throw no("the arrival check is not the minimum")
    } else {
      val bb = balanceBefore ?: ""
      if (bb.isEmpty() || bb.length > 20 || !bb.all { it in '0'..'9' }) throw no("the balance before is not a plain number")
      val before = BigInteger(bb)
      if (before.bitLength() > 64) throw no("the balance before is not a plain number")
      val sum = before.add(minimum)
      if (sum.bitLength() > 64) throw no("the arrival check overflows")
      if (arrival < sum) throw no("the arrival check is below what must arrive")
    }

    // Foxsafe's fee.
    val fx = at("fee")
    if (prog(fx) != TOKEN_PROGRAM || fx.data.size != 10 || fx.data[0] != 12) throw no("fee transfer form")
    if (fx.data[9] != 6) throw no("fee: decimals")
    if (accs(fx) != listOf(userStable, stable, feeAcct, user)) throw no("the fee does not go from your stablecoin account to Foxsafe's fee account")
    val fee = le(fx.data, 1, 8)
    if (fee > (if (buy) amount else quoted).divide(big(FEE_DIVISOR)).add(big(FEE_FLAT))) throw no("the fee is above the limit")
    if (sell && minimum <= fee) throw no("nothing is left after the fee")

    // The close.
    val cl = at("close")
    if (prog(cl) != programOf(payMint) || cl.data.size != 1) throw no("close form")
    if (accs(cl) != listOf(PLACEHOLDER_ACCOUNT, payer, PLACEHOLDER_KEY)) throw no("the helper account is not closed back to the fee payer by the helper key")

    // The placeholders appear only where they belong.
    val iD = index("create", if (first) 1 else 0)
    val iMove = index("move")
    val iClose = index("close")
    ixs.forEachIndexed { x, ix ->
      val has = ix.acc.map { k(it) }
      if (has.contains(PLACEHOLDER_ACCOUNT) && x != iD && x != iMove && x != j && x != iClose) throw no("the helper account where it does not belong")
      if (has.contains(PLACEHOLDER_KEY) && x != iD && x != j && x != iClose) throw no("the helper key where it does not belong")
    }

    // Price (dollars per ounce: both sides have 6 decimals) and size.
    var level = 0
    if (buy) {
      if (amount > minimum.multiply(big(HARD_CEILING))) throw no("the price is above $HARD_CEILING dollars per ounce")
      if (amount > big(LABS_BUY_MAX)) throw no("above the limit for one buy")
      if (amount.multiply(big(100)) > minimum.multiply(big(BUILT_PRICE * 125))) level = 1
    } else {
      if (amount > big(SALE_MAX)) throw no("above the limit for one sale: sell it in parts")
      if (amount.multiply(big(BUILT_PRICE)) > minimum.multiply(big(4))) level = 2
      else if (amount.multiply(big(BUILT_PRICE * 75)) > minimum.multiply(big(100))) level = 1
    }
    return Checked(buy, first, stable, user, payer, amount, minimum, fee, level, keysAt + 32 * 2, keysAt + 32 * da, payMint)
  }

  /**
   * The screens shown before the unlock, from the checked bytes: one, or two when a sale is below a quarter of the
   * usual price (the second asks again, on its own, with its own tick and slide). Native text only.
   */
  fun screens(c: Checked, lang: String, markHex: String?): List<SendSummary.Screen> {
    val t = SendScreenText::t
    val symbol = if (c.stable == USDC) "USDC" else "USDT"
    fun money(units: BigInteger) = SendSummary.unitsText(units.toString(), 6) + " " + symbol
    fun gold(units: BigInteger) = SendSummary.unitsText(units.toString(), 6) + " oz"
    // Dollars per ounce: the most a buyer can pay (rounded up), the least a seller can get (rounded down).
    val perOunce = if (c.buy) c.amount.add(c.minimum).subtract(BigInteger.ONE).divide(c.minimum) else c.minimum.divide(c.amount)
    val usual = BUILT_PRICE.toString()
    val lines = ArrayList<String>()
    if (c.buy) {
      lines.add(t("Receive at least {amount} of PAX Gold", lang, mapOf("amount" to gold(c.minimum))))
      lines.add(t("At most {price} US dollars per ounce", lang, mapOf("price" to perOunce.toString())))
      lines.add(t("Fee: {fee}", lang, mapOf("fee" to money(c.fee))))
      lines.add(t("Total leaving your wallet: {amount}", lang, mapOf("amount" to money(c.amount.add(c.fee)))))
    } else {
      lines.add(t("Fee: {fee}", lang, mapOf("fee" to money(c.fee))))
      lines.add(t("You keep at least {amount}", lang, mapOf("amount" to money(c.minimum.subtract(c.fee)))))
      lines.add(t("At least {price} US dollars per ounce", lang, mapOf("price" to perOunce.toString())))
    }
    lines.add(t("PAX Gold's issuer (Paxos) can freeze, move or burn these tokens.", lang, emptyMap()))
    val first = SendSummary.Screen(
      secure = t("Checked by Foxsafe's secure part", lang, emptyMap()),
      title = if (c.buy) t("Swap {amount} for gold", lang, mapOf("amount" to money(c.amount))) else t("Sell {amount} of gold", lang, mapOf("amount" to gold(c.amount))),
      network = t("on {network}", lang, mapOf("network" to "Solana")), site = "", toLabel = "", to = "", own = "",
      fee = lines.joinToString("\n"), warning = "", tick = "",
      slide = if (c.buy) t("Slide to buy", lang, emptyMap()) else t("Slide to sell", lang, emptyMap()), cancel = t("Cancel", lang, emptyMap()), rawTo = "",
      markHex = markHex,
    )
    if (c.level == 0) return listOf(first)
    val warned = first.copy(
      warning = t("This price is far from the usual gold price.", lang, emptyMap()),
      tick = t("I understand: the usual price was about {usual} US dollars per ounce when this app was built.", lang, mapOf("usual" to usual)),
    )
    if (c.level == 1) return listOf(warned)
    val second = warned.copy(
      title = t("Sell far below the gold price?", lang, emptyMap()), fee = "",
      warning = t("You would get {price} US dollars per ounce. The usual price was about {usual} when this app was built.", lang, mapOf("price" to perOunce.toString(), "usual" to usual)),
      tick = t("I want to sell at this price anyway.", lang, emptyMap()),
    )
    return listOf(warned, second)
  }
}
