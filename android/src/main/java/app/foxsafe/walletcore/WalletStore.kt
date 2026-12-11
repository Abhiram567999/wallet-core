package app.foxsafe.walletcore

import android.content.Context
import androidx.fragment.app.FragmentActivity
import org.json.JSONArray
import org.json.JSONObject
import com.google.protobuf.ByteString
import wallet.core.java.AnySigner
import wallet.core.jni.AnyAddress
import wallet.core.jni.BitcoinScript
import wallet.core.jni.Base58
import wallet.core.jni.Blockchain
import wallet.core.jni.CoinType
import wallet.core.jni.DataVector
import wallet.core.jni.EthereumMessageSigner
import wallet.core.jni.Eip7702
import wallet.core.jni.SolanaAddress
import wallet.core.jni.Curve
import wallet.core.jni.HDWallet
import wallet.core.jni.Hash
import wallet.core.jni.Mnemonic
import wallet.core.jni.PrivateKey
import wallet.core.jni.TransactionCompiler
import wallet.core.jni.TronMessageSigner
import wallet.core.jni.proto.Bitcoin
import wallet.core.jni.proto.Cosmos
import wallet.core.jni.proto.Ethereum
import wallet.core.jni.proto.Tron
import wallet.core.jni.proto.Aptos
import wallet.core.jni.proto.Cardano
import wallet.core.jni.proto.NEAR
import wallet.core.jni.proto.Polkadot
import wallet.core.jni.proto.Ripple
import wallet.core.jni.proto.Stellar
import wallet.core.jni.proto.Sui
import wallet.core.jni.proto.TheOpenNetwork
import wallet.core.jni.proto.Common.SigningError
import wallet.core.jni.proto.TransactionCompiler.PreSigningOutput
import java.math.BigInteger
import java.security.MessageDigest
import java.time.Instant
import java.util.UUID

/** All wallet operations; mirrors ios/WalletStore.swift. Secrets are decrypted only inside [withSecret]. */
class WalletStore(context: Context) {
  private val main: KeyValueStore = MainStore(context)
  private val recovery: KeyValueStore = RecoveryStore(context)
  private val lock = Any()

  companion object {
    const val MIN_PASSCODE = 6
    /** Wrong-passcode limit: where the count is kept, free tries, then the wait after each further wrong try. */
    const val TRIES_KEY = "tries"
    const val TRIES_FREE = 5
    val TRIES_WAIT_MINUTES = longArrayOf(1, 5, 15, 60)
    const val MIN_BACKUP_PASSWORD = 8
    val DEFAULT_COINS = listOf(0, 60, 195, 501)

    /** Chains whose addresses go into the recovery address index (SPEC §5). EVM networks share Ethereum's address. */
    val INDEX_COINS = listOf(0, 2, 3, 60, 118, 144, 145, 148, 195, 354, 397, 501, 607, 637, 784, 1815, 20000714)
    /** Accounts whose addresses go into the recovery address index (it must stay small). */
    const val INDEX_ACCOUNTS = 5
    /** Most accounts one import may create at once. */
    const val MAX_IMPORT_ACCOUNTS = 500
    val SOLANA_PATHS = setOf("phantom", "trust")

    fun coin(v: Int): CoinType = CoinType.createFromValue(v) ?: throw WalletException("INVALID", "unsupported coin $v")
    fun now(): String = Instant.now().toString()
    fun accountsJson(list: List<Account>) =
      JSONArray(list.map { JSONObject().put("index", it.index).put("name", it.name) })
    fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }
    fun unhex(s: String): ByteArray? =
      if (s.length % 2 != 0 || !s.all { it in "0123456789abcdef" }) null
      else ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
  }

  // MARK: models

  data class Account(val index: Int, val name: String)

  data class Record(
    val id: String, val name: String, val kind: String, val coins: List<Int>, val createdAt: String,
    val words: String? = null, val passphrase: String? = null, val keyHex: String? = null, val keyCoin: Int? = null,
    val accounts: List<Account> = listOf(Account(0, "Account 1")),
    /** "phantom" or "trust" (SPEC §2.2); records saved before it existed are "trust". */
    val solanaPath: String = "trust",
  ) {
    fun json(): JSONObject {
      val secret = if (words != null) {
        JSONObject().put("type", "mnemonic").put("words", words).apply { if (!passphrase.isNullOrEmpty()) put("passphrase", passphrase) }
      } else {
        JSONObject().put("type", "privateKey").put("hex", keyHex).put("coin", keyCoin)
      }
      return JSONObject().put("id", id).put("name", name).put("kind", kind).put("coins", JSONArray(coins))
        .put("createdAt", createdAt).put("secret", secret)
        .apply { if (words != null) put("accounts", accountsJson(accounts)).put("solanaPath", solanaPath) }
    }
  }

  private fun parseAccounts(arr: JSONArray?, bad: (String) -> Nothing): List<Account>? {
    if (arr == null) return null
    if (arr.length() == 0) bad("accounts")
    val list = (0 until arr.length()).map {
      val a = arr.getJSONObject(it)
      val i = a.optLong("index", -1)
      if (i !in 0..0x7fffffffL || !a.has("name")) bad("account")
      Account(i.toInt(), a.getString("name"))
    }
    if (list.map { it.index }.toSet().size != list.size) bad("duplicate account")
    return list
  }

  private fun encodeVault(records: List<Record>): ByteArray =
    JSONObject().put("v", 1).put("wallets", JSONArray(records.map { it.json() })).toString().toByteArray(Charsets.UTF_8)

  private fun decodeVault(data: ByteArray): List<Record> {
    val p = try { JSONObject(String(data, Charsets.UTF_8)) } catch (_: Exception) { throw WalletException("INVALID", "unsupported vault data") }
    if (p.optInt("v") != 1) throw WalletException("INVALID", "unsupported vault data")
    val wallets = p.optJSONArray("wallets") ?: throw WalletException("INVALID", "unsupported vault data")
    return (0 until wallets.length()).map { i ->
      val w = wallets.getJSONObject(i)
      fun bad(what: String): Nothing = throw WalletException("INVALID", "wallet $i: $what")
      val id = w.optString("id").ifEmpty { bad("id") }
      val kind = w.optString("kind").takeIf { it in setOf("multi", "single", "hd") } ?: bad("kind")
      val coinsArr = w.optJSONArray("coins") ?: bad("coins")
      val coins = (0 until coinsArr.length()).map { coinsArr.getInt(it) }
      val s = w.optJSONObject("secret") ?: bad("secret")
      val r = when (s.optString("type")) {
        "mnemonic" -> {
          val words = s.optString("words")
          if (words.split(" ").size !in setOf(12, 15, 18, 21, 24)) bad("mnemonic")
          Record(id, w.optString("name"), kind, coins, w.optString("createdAt"), words = words, passphrase = s.optString("passphrase").ifEmpty { null })
        }
        "privateKey" -> {
          val hexKey = s.optString("hex")
          if (hexKey.length != 64 || unhex(hexKey) == null) bad("private key")
          if (kind != "single") bad("a private-key wallet must be single-chain")
          Record(id, w.optString("name"), kind, coins, w.optString("createdAt"), keyHex = hexKey, keyCoin = s.getInt("coin"))
        }
        else -> bad("unknown secret type")
      }
      if (r.keyHex != null && coins.size != 1) bad("a private-key wallet has exactly one coin")
      if (coins.isEmpty()) bad("coins")
      val accounts = parseAccounts(w.optJSONArray("accounts"), ::bad)
      if (accounts != null && r.words == null) bad("accounts")
      val withAccounts = if (accounts != null) r.copy(accounts = accounts) else r
      if (!w.has("solanaPath")) withAccounts
      else {
        val sp = w.opt("solanaPath") as? String
        if (r.words == null || sp !in SOLANA_PATHS) bad("solanaPath")
        withAccounts.copy(solanaPath = sp!!)
      }
    }
  }

  /** Public info; phrase wallets saved before the Solana path existed report "trust". */
  private fun info(s: JSONObject): JSONObject = s.getJSONObject("info").apply {
    if (optString("secretType") == "mnemonic" && !has("solanaPath")) put("solanaPath", "trust")
  }

  private fun load(id: String): JSONObject =
    JSONObject(main.get("w.$id") ?: throw WalletException("NOT_FOUND", "no wallet $id"))

  // MARK: passcode

  fun hasPasscode(): Boolean = synchronized(lock) { main.get("passcode") != null }

  fun setPasscode(passcode: String) = synchronized(lock) {
    if (main.get("passcode") != null) throw WalletException("PASSCODE", "a passcode is already set; use changePasscode")
    writePasscode(passcode, null)
  }

  private fun writePasscode(passcode: String, recoverySalt: Triple<String, Int, Int>?) {
    if (passcode.length < MIN_PASSCODE) throw WalletException("PASSCODE", "at least $MIN_PASSCODE characters")
    val salt = Envelope.random(16)
    val hash = Envelope.argon2id(passcode, salt, Envelope.DEFAULT_M, Envelope.DEFAULT_T)
    main.set("passcode", JSONObject().put("v", 1).put("salt", Envelope.b64(salt)).put("m", Envelope.DEFAULT_M)
      .put("t", Envelope.DEFAULT_T).put("hash", Envelope.b64(hash)).toString())
    val meta = recoverySalt ?: Triple(Envelope.b64(Envelope.random(16)), Envelope.DEFAULT_M, Envelope.DEFAULT_T)
    recovery.set("meta", JSONObject().put("v", 1).put("salt", meta.first).put("m", meta.second).put("t", meta.third).toString())
  }

  private fun checkPasscode(passcode: String): Boolean {
    val v = JSONObject(main.get("passcode") ?: throw WalletException("PASSCODE", "no passcode set"))
    triesAllowed()
    val hash = Envelope.argon2id(passcode, Envelope.unb64(v.getString("salt")), v.getInt("m"), v.getInt("t"))
    val ok = MessageDigest.isEqual(hash, Envelope.unb64(v.getString("hash")))
    recordTry(ok)
    return ok
  }

  // Wrong-passcode limit, kept below the app so a changed app can't skip it (security audit 15 Nov 2026).
  // The first 5 wrong tries are free; then each further wrong try locks passcode checks for 1, 5, 15, then
  // 60 minutes. A right passcode clears the count. Nothing is ever erased by wrong tries.

  /** Milliseconds still to wait after [n] wrong tries, the last at [at]. */
  internal fun triesWaitLeft(n: Int, at: Long, now: Long): Long {
    if (n < TRIES_FREE) return 0
    val wait = TRIES_WAIT_MINUTES[minOf(n - TRIES_FREE, TRIES_WAIT_MINUTES.size - 1)] * 60_000L
    // A clock moved backwards doesn't shorten the wait.
    return maxOf(0L, wait - maxOf(0L, now - at))
  }

  private fun triesAllowed() {
    val s = runCatching { JSONObject(main.get(TRIES_KEY) ?: return) }.getOrNull() ?: return
    val left = triesWaitLeft(s.optInt("n"), s.optLong("at"), System.currentTimeMillis())
    if (left > 0) throw WalletException("PASSCODE", "too many wrong tries; try again in ${(left + 59_999) / 60_000} min")
  }

  private fun recordTry(ok: Boolean) {
    if (ok) { if (main.get(TRIES_KEY) != null) main.delete(TRIES_KEY); return }
    val n = runCatching { JSONObject(main.get(TRIES_KEY) ?: "{}").optInt("n") }.getOrDefault(0) + 1
    runCatching { main.set(TRIES_KEY, JSONObject().put("n", n).put("at", System.currentTimeMillis()).toString()) }
  }

  private fun requirePasscode(passcode: String) {
    if (!checkPasscode(passcode)) throw WalletException("PASSCODE", "wrong passcode")
  }

  fun verifyPasscode(passcode: String): Boolean = synchronized(lock) { checkPasscode(passcode) }

  private fun meta(): JSONObject = JSONObject(recovery.get("meta") ?: throw WalletException("PASSCODE", "no passcode set"))

  fun changePasscode(old: String, new: String) = synchronized(lock) {
    requirePasscode(old)
    val cache = Envelope.KeyCache()
    try {
      val entries = recovery.keys("w.").map { it to decodeVault(Envelope.open(recovery.get(it)!!, Envelope.Source.Passcode(old), Envelope.Kind.RECOVERY, cache)) }
      val backupKey = main.get("backup")?.let { Envelope.open(JSONObject(it).getString("key"), Envelope.Source.Passcode(old), Envelope.Kind.RECOVERY, cache) }
      writePasscode(new, null)
      val m = meta()
      if (backupKey != null) {
        try {
          val b = JSONObject(main.get("backup")!!)
          b.put("key", Envelope.seal(Envelope.Kind.RECOVERY, backupKey, Envelope.Source.Passcode(new),
            Envelope.unb64(m.getString("salt")), m.getInt("m"), m.getInt("t"), cache))
          main.set("backup", b.toString())
        } finally {
          backupKey.fill(0)
        }
      }
      for ((account, recs) in entries) {
        recovery.set(account, Envelope.seal(Envelope.Kind.RECOVERY, encodeVault(recs), Envelope.Source.Passcode(new),
          Envelope.unb64(m.getString("salt")), m.getInt("m"), m.getInt("t"), cache))
      }
    } finally {
      cache.wipe()
    }
  }

  // MARK: creating and importing

  fun createWallet(name: String, kind: String, coin: Int?, wordCount: Int, coins: List<Int>?, passcode: String): JSONObject {
    if (wordCount != 12 && wordCount != 24) throw WalletException("INVALID", "wordCount must be 12 or 24")
    // Entropy from the OS secure random generator, never the library's own.
    val entropy = Envelope.random(if (wordCount == 12) 16 else 32)
    val words = try { HDWallet(entropy, "").mnemonic() } finally { entropy.fill(0) }
    return addMnemonic(name, words, null, kind, coin, coins, "phantom", 1, passcode)
  }

  /** [accountCount] > 1 (hd only) brings back accounts 0 … n-1 at once, e.g. the ones the app found on the networks. */
  fun importMnemonic(
    name: String, words: String, passphrase: String?, kind: String, coin: Int?, coins: List<Int>?,
    solanaPath: String, accountCount: Int, passcode: String,
  ): JSONObject {
    val normalized = normalise(words)
    if (!Mnemonic.isValid(normalized)) throw WalletException("INVALID", "this secret phrase is not valid")
    return addMnemonic(name, normalized, passphrase, kind, coin, coins, solanaPath, accountCount, passcode)
  }

  private fun normalise(words: String) = words.lowercase().trim().split(Regex("\\s+")).joinToString(" ")

  private fun addMnemonic(
    name: String, words: String, passphrase: String?, kind: String, coin: Int?, coins: List<Int>?,
    solanaPath: String, accountCount: Int, passcode: String,
  ): JSONObject {
    if (solanaPath !in SOLANA_PATHS) throw WalletException("INVALID", "solanaPath must be phantom or trust")
    if (accountCount !in 1..MAX_IMPORT_ACCOUNTS) throw WalletException("INVALID", "bad number of accounts")
    if (accountCount != 1 && kind != "hd") throw WalletException("INVALID", "only HD wallets have more accounts")
    val walletCoins = when (kind) {
      "multi", "hd" -> (coins ?: DEFAULT_COINS).onEach { coin(it) }
      "single" -> listOf(coin(coin ?: throw WalletException("INVALID", "a single-chain wallet needs a coin")).value())
      else -> throw WalletException("INVALID", "kind must be single, multi or hd")
    }
    val r = Record(
      UUID.randomUUID().toString(), name, kind, walletCoins, now(), words = words, passphrase = passphrase,
      accounts = (0 until accountCount).map { Account(it, "Account ${it + 1}") }, solanaPath = solanaPath,
    )
    synchronized(lock) {
      requirePasscode(passcode)
      return info(store(r, passcode))
    }
  }

  fun importPrivateKey(name: String, privateKey: String, coinValue: Int, passcode: String): JSONObject {
    val c = coin(coinValue)
    val data = parsePrivateKey(privateKey, c)
    val hexKey = hex(data)
    try {
      if (!PrivateKey.isValid(data, c.curve())) throw WalletException("INVALID", "this private key is not valid for the chosen network")
    } finally {
      data.fill(0)
    }
    val r = Record(UUID.randomUUID().toString(), name, "single", listOf(coinValue), now(), keyHex = hexKey, keyCoin = coinValue)
    synchronized(lock) {
      requirePasscode(passcode)
      return info(store(r, passcode))
    }
  }

  /**
   * Hex (with or without 0x). For Solana also base58 of the 64-byte secret key
   * (private + public, as Phantom and Solflare export it) or of the 32-byte key,
   * and the Solana CLI's JSON array (SPEC §2.2).
   */
  private fun parsePrivateKey(input: String, c: CoinType): ByteArray {
    fun bad(): Nothing = throw WalletException("INVALID", "this private key is not valid for the chosen network")
    val text = input.trim()
    val hexKey = text.lowercase().removePrefix("0x")
    if (hexKey.length == 64) unhex(hexKey)?.let { return it }
    if (c != CoinType.SOLANA) bad()
    val raw: ByteArray = if (text.startsWith("[")) {
      val arr = runCatching { JSONArray(text) }.getOrNull() ?: bad()
      ByteArray(arr.length()) { i -> arr.optInt(i, -1).takeIf { it in 0..255 }?.toByte() ?: bad() }
    } else {
      Base58.decodeNoCheck(text) ?: bad()
    }
    try {
      return when (raw.size) {
        32 -> raw.copyOf()
        64 -> {
          val secret = raw.copyOfRange(0, 32)
          if (!PrivateKey.isValid(secret, c.curve()) || !PrivateKey(secret).publicKeyEd25519.data().contentEquals(raw.copyOfRange(32, 64))) {
            secret.fill(0)
            throw WalletException("INVALID", "this Solana key doesn't match its own public key")
          }
          secret
        }
        else -> bad()
      }
    } finally {
      raw.fill(0)
    }
  }

  /** Main copy plus recovery entry for one wallet. Caller holds the lock and checked the passcode. */
  /** [previous] addresses (same secret and Solana path) are reused, so adding an account only derives that account. */
  private fun store(
    r: Record, passcode: String?, cache: Envelope.KeyCache? = null, writeRecovery: Boolean = true, keep: JSONObject? = null,
    previous: JSONObject? = null,
  ): JSONObject {
    val coins = keep?.optJSONArray("coins")?.let { a -> (0 until a.length()).map { a.getInt(it) } } ?: r.coins
    val addresses = deriveAddresses(r, coins, previous)
    val dataKey = Envelope.random(32)
    val envelope: String
    val wrapped: ByteArray
    try {
      envelope = Envelope.seal(Envelope.Kind.DEVICE, encodeVault(listOf(r)), Envelope.Source.Key(dataKey))
      wrapped = KeyVault.wrap(dataKey)
    } finally {
      dataKey.fill(0)
    }
    val info = JSONObject().put("id", r.id).put("name", keep?.optString("name") ?: r.name).put("kind", r.kind)
      .put("secretType", if (r.words != null) "mnemonic" else "privateKey")
      .put("coins", keep?.optJSONArray("coins") ?: JSONArray(r.coins))
      .put("createdAt", r.createdAt)
      .put("backup", keep?.optJSONObject("backup") ?: JSONObject().put("manual", false).put("cloud", false))
      .put("accounts", accountsJson(r.accounts))
      .apply { if (r.words != null) put("solanaPath", r.solanaPath) }
    val stored = JSONObject().put("info", info)
      .put("addresses", JSONObject(addresses.mapValues { JSONObject(it.value as Map<*, *>) } as Map<*, *>))
      .put("wrappedKey", Envelope.b64(wrapped)).put("envelope", envelope)
    if (writeRecovery && passcode != null) {
      val m = meta()
      val entry = Envelope.seal(Envelope.Kind.RECOVERY, encodeVault(listOf(r)), Envelope.Source.Passcode(passcode),
        Envelope.unb64(m.getString("salt")), m.getInt("m"), m.getInt("t"), cache)
      recovery.set("w.${r.id}", entry)
      val indexed = r.accounts.map { it.index }.sorted().take(INDEX_ACCOUNTS)
      recovery.set("i.${r.id}", AddressIndex.build(indexed.flatMap { i -> INDEX_COINS.mapNotNull { addresses[i.toString()]?.get(it.toString()) } }))
    }
    main.set("w.${r.id}", stored.toString())
    writeLabel(info)
    return stored
  }

  /**
   * What a wallet looks like (name, account names, networks, backup state) next to its recovery copy,
   * so a restore brings back the names the user chose. No secrets.
   */
  private fun writeLabel(info: JSONObject) {
    runCatching {
      recovery.set(
        "l.${info.getString("id")}",
        JSONObject().put("name", info.getString("name")).put("accounts", info.getJSONArray("accounts"))
          .put("coins", info.getJSONArray("coins")).put("backup", info.getJSONObject("backup")).toString(),
      )
    }
  }

  private fun readLabel(id: String): JSONObject? = recovery.get("l.$id")?.let { runCatching { JSONObject(it) }.getOrNull() }

  // MARK: addresses

  /**
   * Public addresses, derived once while the secret is at hand. Account 0 gets
   * every chain, so more chains can be switched on without the secret; other
   * accounts get the wallet's chains and the recovery-index chains (every
   * chain for 100 accounts would be ~1 MB and seconds of work).
   */
  private fun deriveAddresses(r: Record, coins: List<Int>, previous: JSONObject? = null): Map<String, Map<String, String>> {
    val out = LinkedHashMap<String, Map<String, String>>()
    if (r.words != null) {
      val hd by lazy { HDWallet(r.words, r.passphrase ?: "") }
      val all = CoinType.values().toList()
      val others = (coins + INDEX_COINS).toSet().mapNotNull { CoinType.createFromValue(it) }
      for (a in r.accounts) {
        val byCoin = LinkedHashMap<String, String>()
        previous?.optJSONObject(a.index.toString())?.let { p -> p.keys().forEach { byCoin[it] = p.getString(it) } }
        for (c in if (a.index == 0) all else others) {
          val k = c.value().toString()
          if (k !in byCoin) byCoin[k] = address(hd, c, a.index, r.solanaPath)
        }
        out[a.index.toString()] = byCoin
      }
    } else {
      val c = coin(r.keyCoin!!)
      val key = PrivateKey(unhex(r.keyHex!!))
      val list = if (c.blockchain() == Blockchain.ETHEREUM) CoinType.values().filter { it.blockchain() == Blockchain.ETHEREUM } else listOf(c)
      out["0"] = list.associate { it.value().toString() to it.deriveAddress(key) }
    }
    return out
  }

  // MARK: HD accounts (SPEC §2.1, mirrors src/hd.ts)

  private fun blockchainName(c: CoinType) = when (c.blockchain()) {
    Blockchain.ETHEREUM -> "ethereum"
    Blockchain.TRON -> "tron"
    Blockchain.COSMOS -> "cosmos"
    else -> "other"
  }

  private fun basePath(c: CoinType, solanaPath: String) =
    if (c == CoinType.SOLANA && solanaPath == "phantom") "m/44'/501'/0'/0'" else c.derivationPath()

  fun accountPath(c: CoinType, index: Int, solanaPath: String): String {
    val base = basePath(c, solanaPath)
    if (index == 0) return base
    if (index < 0) throw WalletException("INVALID", "bad account index")
    val parts = base.split("/").toMutableList()
    if (parts.first() != "m" || parts.size < 4) throw WalletException("CRYPTO", "unexpected path $base")
    if (blockchainName(c) in setOf("ethereum", "tron", "cosmos") || parts[3] != "0'") {
      parts[parts.size - 1] = if (parts.last().endsWith("'")) "$index'" else "$index"
    } else {
      parts[3] = "$index'"
    }
    return parts.joinToString("/")
  }

  /** True when account 0 is the library's default path, which has a faster call. */
  private fun isDefault(c: CoinType, index: Int, solanaPath: String) = index == 0 && !(c == CoinType.SOLANA && solanaPath == "phantom")

  private fun key(hd: HDWallet, c: CoinType, index: Int, solanaPath: String): PrivateKey =
    if (isDefault(c, index, solanaPath)) hd.getKeyForCoin(c) else hd.getKey(c, accountPath(c, index, solanaPath))

  private fun address(hd: HDWallet, c: CoinType, index: Int, solanaPath: String): String =
    if (isDefault(c, index, solanaPath)) hd.getAddressForCoin(c) else c.deriveAddress(key(hd, c, index, solanaPath))

  fun list(): JSONArray = synchronized(lock) {
    JSONArray(main.keys("w.").map { info(load(it.removePrefix("w."))) }.sortedBy { it.getString("createdAt") })
  }

  fun addresses(id: String, coins: List<Int>, account: Int): JSONArray = synchronized(lock) {
    val s = load(id)
    val addrs = s.getJSONObject("addresses").optJSONObject(account.toString()) ?: throw WalletException("NOT_FOUND", "no account $account")
    val mnemonic = info(s).getString("secretType") == "mnemonic"
    val solanaPath = info(s).optString("solanaPath", "trust")
    JSONArray(coins.mapNotNull { v ->
      val a = addrs.optString(v.toString()).ifEmpty { null } ?: return@mapNotNull null
      JSONObject().put("coin", v).put("address", a).put("derivationPath", if (mnemonic) accountPath(coin(v), account, solanaPath) else "")
    })
  }

  /** Adds the next HD account: the secret derives its addresses, the passcode updates the recovery copy. */
  fun addAccount(id: String, name: String?, passcode: String, activity: FragmentActivity?): JSONObject = synchronized(lock) {
    requirePasscode(passcode)
    val s = load(id)
    if (info(s).getString("kind") != "hd") throw WalletException("INVALID", "only HD wallets have more accounts; create a new wallet instead")
    withSecret(id, activity, "Add an account") { stored ->
      val r = withCurrentNames(stored, info(s))
      val next = (r.accounts.maxOfOrNull { it.index } ?: 0) + 1
      info(store(r.copy(accounts = r.accounts + Account(next, name ?: "Account ${next + 1}")), passcode, keep = info(s), previous = s.getJSONObject("addresses")))
    }
  }

  fun removeAccount(id: String, index: Int, passcode: String, activity: FragmentActivity?): JSONObject = synchronized(lock) {
    requirePasscode(passcode)
    if (index == 0) throw WalletException("INVALID", "the first account can't be removed")
    val s = load(id)
    withSecret(id, activity, "Remove an account") { stored ->
      val r = withCurrentNames(stored, info(s))
      if (r.accounts.none { it.index == index }) throw WalletException("NOT_FOUND", "no account $index")
      info(store(r.copy(accounts = r.accounts.filter { it.index != index }), passcode, keep = info(s), previous = s.getJSONObject("addresses")))
    }
  }

  /** Account names live in the public info (renames don't need the secret); carry them into the sealed record. */
  private fun withCurrentNames(r: Record, info: JSONObject): Record {
    val arr = info.optJSONArray("accounts") ?: return r
    val names = (0 until arr.length()).associate { arr.getJSONObject(it).getInt("index") to arr.getJSONObject(it).getString("name") }
    return r.copy(accounts = r.accounts.map { a -> names[a.index]?.let { a.copy(name = it) } ?: a })
  }

  fun renameAccount(id: String, index: Int, name: String): JSONObject = update(id) { info ->
    val arr = info.getJSONArray("accounts")
    val i = (0 until arr.length()).firstOrNull { arr.getJSONObject(it).getInt("index") == index }
      ?: throw WalletException("NOT_FOUND", "no account $index")
    arr.getJSONObject(i).put("name", name)
  }

  fun update(id: String, change: (JSONObject) -> Unit): JSONObject = synchronized(lock) {
    val s = load(id)
    change(info(s))
    main.set("w.$id", s.toString())
    writeLabel(info(s))
    info(s)
  }

  /** Changes the chains shown. If an account lacks an address for a new chain, it is derived now (needs the secret). */
  fun setCoins(id: String, coins: List<Int>, activity: FragmentActivity?): JSONObject = synchronized(lock) {
    val s = load(id)
    val info = info(s)
    if (info.getString("secretType") != "mnemonic") throw WalletException("INVALID", "a private-key wallet keeps its one network")
    if (coins.isEmpty()) throw WalletException("INVALID", "choose at least one coin")
    coins.forEach { coin(it) }
    info.put("coins", JSONArray(coins))
    val addrs = s.getJSONObject("addresses")
    if (addrs.keys().asSequence().any { a -> coins.any { !addrs.getJSONObject(a).has(it.toString()) } }) {
      val derived = withSecret(id, activity, "Add the network") { deriveAddresses(withCurrentNames(it, info), coins, addrs) }
      s.put("addresses", JSONObject(derived.mapValues { JSONObject(it.value as Map<*, *>) } as Map<*, *>))
    }
    main.set("w.$id", s.toString())
    info
  }

  /** Switches how Solana addresses are derived (SPEC §2.2); only the Solana addresses change. */
  fun setSolanaPath(id: String, solanaPath: String, passcode: String, activity: FragmentActivity?): JSONObject = synchronized(lock) {
    if (solanaPath !in SOLANA_PATHS) throw WalletException("INVALID", "solanaPath must be phantom or trust")
    requirePasscode(passcode)
    val s = load(id)
    if (info(s).getString("secretType") != "mnemonic") throw WalletException("INVALID", "only phrase wallets have a Solana path")
    val kept = JSONObject(s.getJSONObject("addresses").toString()).apply {
      keys().forEach { getJSONObject(it).remove(CoinType.SOLANA.value().toString()) }
    }
    withSecret(id, activity, "Change the Solana address") { stored ->
      info(store(withCurrentNames(stored, info(s)).copy(solanaPath = solanaPath), passcode, keep = info(s), previous = kept))
    }
  }

  /** Removes a wallet after the fingerprint / face prompt: unlocking the wallet's own key proves it's the owner. */
  fun deleteWithBiometrics(id: String, reason: String, activity: FragmentActivity?) = synchronized(lock) {
    load(id)
    withSecret(id, activity, reason) { it }
    main.delete("w.$id")
    recovery.delete("w.$id")
    recovery.delete("i.$id")
    runCatching { recovery.delete("l.$id") }
  }

  fun delete(id: String, passcode: String) = synchronized(lock) {
    requirePasscode(passcode)
    load(id)
    main.delete("w.$id")
    recovery.delete("w.$id")
    recovery.delete("i.$id")
    runCatching { recovery.delete("l.$id") }
  }

  // MARK: using secrets

  /** Decrypts one wallet for the length of [body]; on a real device the user unlocks with fingerprint / face / PIN. */
  private fun <T> withSecret(id: String, activity: FragmentActivity?, title: String, body: (Record) -> T): T {
    val s = load(id)
    val cipher = KeyVault.authenticate(activity, title, KeyVault.unwrapCipher())
    val dataKey = KeyVault.unwrap(cipher, Envelope.unb64(s.getString("wrappedKey")))
    try {
      val r = decodeVault(Envelope.open(s.getString("envelope"), Envelope.Source.Key(dataKey), Envelope.Kind.DEVICE)).first()
      if (r.id != id) throw WalletException("CRYPTO", "stored wallet does not match its id")
      return body(r)
    } finally {
      dataKey.fill(0)
    }
  }

  private fun privateKey(r: Record, c: CoinType, account: Int): PrivateKey {
    if (r.words != null) {
      if (r.accounts.none { it.index == account }) throw WalletException("NOT_FOUND", "no account $account")
      return key(HDWallet(r.words, r.passphrase ?: ""), c, account, r.solanaPath)
    }
    if (account != 0) throw WalletException("NOT_FOUND", "no account $account")
    val own = coin(r.keyCoin!!)
    if (own != c && !(own.blockchain() == Blockchain.ETHEREUM && c.blockchain() == Blockchain.ETHEREUM)) {
      throw WalletException("INVALID", "this wallet is not for that network")
    }
    return PrivateKey(unhex(r.keyHex!!))
  }

  /** Pre-image hash → sign → compile (SPEC §7). The key never reaches JavaScript. */
  fun signTransaction(id: String, coinValue: Int, inputB64: String, account: Int, activity: FragmentActivity?, hint: String? = null): String =
    signTransactions(id, coinValue, listOf(inputB64), account, activity, hint)[0]

  // MARK: Secure send screen (SPEC §7.13)

  /** [json] = the app's hint {lang?, to?}. Only the language and a Solana owner address (checked) are taken from it. */
  private fun sendHint(json: String?): Pair<String, String?> {
    val h = runCatching { JSONObject(json ?: return "en" to null) }.getOrNull() ?: return "en" to null
    val lang = h.optString("lang").takeIf { SendScreenText.all.containsKey(it) } ?: "en"
    return lang to h.optString("to").ifEmpty { null }
  }

  /** Every public address of every wallet on this phone (for "your own address"). Caller holds the lock. */
  private fun ownAddresses(): Set<String> {
    val out = mutableSetOf<String>()
    for (key in main.keys("w.")) {
      val all = runCatching { load(key.removePrefix("w.")).getJSONObject("addresses") }.getOrNull() ?: continue
      for (acc in all.keys()) {
        val byCoin = all.optJSONObject(acc) ?: continue
        for (coinKey in byCoin.keys()) byCoin.optString(coinKey).takeIf { it.isNotEmpty() }?.let { out += if (it.startsWith("0x")) it.lowercase() else it }
      }
    }
    return out
  }

  /** Shows the secure send screen and throws if the user cancels. Caller holds the lock; runs before the prompt. */
  private fun confirmSend(summary: SendSummary, activity: FragmentActivity?, lang: String, site: String? = null, feeIsToken: Boolean = false, hint: String? = null) {
    val to = if (summary.to.startsWith("0x")) summary.to.lowercase() else summary.to
    val own = to.isNotEmpty() && to in ownAddresses()
    val colour = runCatching { SendSummary.BUTTON_COLOURS[JSONObject(hint ?: "{}").optString("color")] }.getOrNull()
    val screen = summary.screen(lang, own, site, feeIsToken).copy(markHex = colour)
    if (!SecureSendScreen.confirm(activity, screen)) throw WalletException("INVALID", "send cancelled")
  }

  /** The `hint` string inside a dApp request JSON, if any. */
  private fun dappHint(request: String): String? = runCatching { JSONObject(request).optString("hint").ifEmpty { null } }.getOrNull()

  /**
   * A transaction plus Foxsafe's network-fee extras with one fingerprint / face prompt (gasless).
   * The batch rule is enforced here, below the app (SPEC §7.2). After the first transaction, each
   * extra one must be either THE fee transfer (at most 5 USDT to Foxsafe's fee wallet, at most one)
   * or an energy payment (plain TRX, at most 0.5 TRX, at most two; Foxsafe tops the wallet up with
   * that TRX first, founder 14 Nov 2026), all from this wallet. So even a tampered app can't use one
   * prompt to pay anyone else more than 2 × 0.5 TRX.
   */
  fun signTransactions(id: String, coinValue: Int, inputsB64: List<String>, account: Int, activity: FragmentActivity?, hint: String? = null): List<String> = synchronized(lock) {
    val c = coin(coinValue)
    if (inputsB64.size !in 1..4) throw WalletException("INVALID", "bad inputs")
    // A TRON input can carry a second transaction as raw JSON, which the signer would sign INSTEAD of
    // the `transaction` the rules below read. Every TRON input is rebuilt from its `transaction` only.
    val inputs = inputsB64.map { Envelope.unb64(it) }.map { if (c == CoinType.TRON) tronTransactionOnly(it) else it }
    // Checked before the prompt, so a refused batch never asks.
    val extras = inputs.drop(1).map { gaslessExtraOwner(it, c) }
    if (extras.count { it.first == GaslessExtra.FEE } > 1) throw WalletException("INVALID", "only one fee transfer is allowed")
    if (extras.count { it.first == GaslessExtra.ENERGY } > 2) throw WalletException("INVALID", "at most two energy payments are allowed")
    // What is really signed, on a screen the app can't draw or press (SPEC §7.13).
    val (lang, hintTo) = sendHint(hint)
    confirmSend(SendSummary.read(inputs, c, hintTo), activity, lang, hint = hint)
    withSecret(id, activity, if (inputs.size > 1) "Confirm the transfer and its network fee" else "Confirm the transaction") { r ->
      val key = privateKey(r, c, account)
      val own = c.deriveAddress(key)
      if (extras.any { it.second != own }) throw WalletException("INVALID", "the network fee is not paid from this wallet")
      inputs.map { signOne(it, key, c) }
    }
  }

  /** Foxsafe's fee wallets and the largest amounts one prompt may pay. Changing them needs a new build on purpose. */
  private object FeePolicy {
    const val TRON_USDT = "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"
    const val TRON_FEE_WALLET = "TRmToStoTAxU414feHAS67w33Qzi4VyEVJ"
    /** Fees may go to the founder's hardware wallet or to the Vault (build 19 on, §7.10). */
    val TRON_FEE_WALLETS: Set<String> get() = if (VaultPolicy.VAULT.isEmpty()) setOf(TRON_FEE_WALLET) else setOf(TRON_FEE_WALLET, VaultPolicy.VAULT)
    val MAX_FEE: BigInteger = BigInteger.valueOf(5_000_000) // 5 USDT (6 decimals)
    const val MAX_ENERGY_PAYMENT_SUN = 500_000L // 0.5 TRX
  }

  private enum class GaslessExtra { FEE, ENERGY }

  /**
   * A TRON SigningInput holding ONLY its `transaction`. Trust Wallet Core signs `raw_json` instead of
   * `transaction` when both are present, so a rule that reads `transaction` could be shown a small decoy
   * while something else is signed (security audit 15 Nov 2026). Raw JSON is refused; a key or any other
   * extra field is dropped by rebuilding the input.
   */
  private fun tronTransactionOnly(data: ByteArray): ByteArray {
    val input = try { Tron.SigningInput.parseFrom(data) } catch (e: Exception) { throw WalletException("INVALID", "bad input") }
    if (input.rawJson.isNotEmpty() || !input.hasTransaction()) throw WalletException("INVALID", "this TRON transaction is in a form Foxsafe does not sign")
    return Tron.SigningInput.newBuilder().setTransaction(input.transaction).build().toByteArray()
  }

  /** What an extra gasless transaction is, and its sender; throws if it is neither. */
  private fun gaslessExtraOwner(data: ByteArray, c: CoinType): Pair<GaslessExtra, String> {
    if (c != CoinType.TRON) throw WalletException("INVALID", "a second transaction is allowed only for TRON network fees")
    val tx = Tron.SigningInput.parseFrom(data).transaction
    if (tx.hasTransferTrc20Contract()) {
      val t = tx.transferTrc20Contract
      if (t.contractAddress != FeePolicy.TRON_USDT || t.toAddress !in FeePolicy.TRON_FEE_WALLETS) {
        throw WalletException("INVALID", "the fee transfer does not go to Foxsafe's fee wallet")
      }
      val amount = BigInteger(1, t.amount.toByteArray())
      if (amount.signum() <= 0 || amount > FeePolicy.MAX_FEE) throw WalletException("INVALID", "the fee is above 5 USDT")
      return GaslessExtra.FEE to t.ownerAddress
    }
    if (tx.hasTransfer()) {
      val t = tx.transfer
      if (t.amount <= 0 || t.amount > FeePolicy.MAX_ENERGY_PAYMENT_SUN) throw WalletException("INVALID", "an energy payment is above 0.5 TRX")
      if (tx.memo.isNotEmpty()) throw WalletException("INVALID", "an energy payment can't carry a note")
      return GaslessExtra.ENERGY to t.ownerAddress
    }
    throw WalletException("INVALID", "the second transaction is not a fee transfer")
  }

  // MARK: Vault payouts (SPEC §7.10)

  /**
   * Foxsafe's Vault: a normal TRON account on the founder's phone that collects the network fees.
   * The server only PREPARES refill rounds; this signs a round's payouts with ONE prompt, and only for
   * the Vault. Compiled in on purpose: an app update can't widen it.
   */
  object VaultPolicy {
    /** The Vault's TRON address. Empty = no Vault in this build (signVaultRound refuses everything). */
    const val VAULT = "TR9dqsxAgkBpG5oDMA8FQmPjzfqNBErczM"
    /** USDT may only go here (the founder's hardware wallet: the round's profit). */
    const val HARDWARE_WALLET = "TRmToStoTAxU414feHAS67w33Qzi4VyEVJ"
    const val MAX_INPUTS = 8
    /** Most TRX one round may pay, and most TRX the Vault may pay in one UTC day (founder, 16 Nov 2026). */
    const val MAX_TRX_PER_ROUND_SUN = 1_000_000_000L // 1,000 TRX
    const val MAX_TRX_PER_DAY_SUN = 1_000_000_000L // 1,000 TRX
    /** The only addresses Vault TRX may go to (founder checked them, 16 Nov 2026). A new deposit address needs a new build. */
    val TRX_RECEIVERS = setOf(
      "TT2mzRS777y9518hxKfVL2DTuMG1BpUSqE", // Netts deposit
      "TJm8MZnZWJdV9ArThSBBtSmSktanSdhe79", // CatFee deposit
      "THeYpVaHfJkT99TbTskXqeEmi8AyiqYn2U", // TronSave deposit
      "TB7nNA9KGhXAsjreaGZmuasTdfYEZhx4Yw", // Foxsafe's top-up wallet (0.1 TRX route)
      // "Send 0.1 TRX, get energy" sellers (energy for the profit transfer), as in the app's energySellers.ts.
      "TXQ6ejLmJuptqNvRDTFuC8GFzamWeCscLb", "TW1MxjQSJdSFBEU5gwciN6668WfRUggQjv", "TKnrsgMVMg5eo4eXb7mCmcUzBsGBoukgiB",
      "TN6U9hEWe6xYRFwWCqubMh1GG8YdqvhiYH", "TRy4P7VtpXWeoekqqyJjGzavQeFA4h5XhL",
    )
    /** TRX signed today: {day: "YYYY-MM-DD" (UTC), sun}. */
    const val SPENT_KEY = "vault.spent"

    fun today(now: Long = System.currentTimeMillis()): String =
      java.text.SimpleDateFormat("yyyy-MM-dd", java.util.Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("UTC") }.format(java.util.Date(now))
  }

  /** TRX the Vault has signed for today (UTC). */
  private fun vaultSpentToday(): Long {
    val s = runCatching { JSONObject(main.get(VaultPolicy.SPENT_KEY) ?: return 0L) }.getOrNull() ?: return 0L
    return if (s.optString("day") == VaultPolicy.today()) maxOf(0L, s.optLong("sun")) else 0L
  }

  /**
   * Signs a Vault payout round: 1–8 TRON transactions from the Vault, each either plain TRX (any
   * receiver; at most 3,000 TRX in all) or USDT to the founder's hardware wallet. No notes. Shape
   * first, then the Vault check, both before the prompt; after it, the key must be the Vault's.
   */
  fun signVaultRound(id: String, coinValue: Int, inputsB64: List<String>, account: Int, activity: FragmentActivity?): List<String> = synchronized(lock) {
    val c = coin(coinValue)
    if (c != CoinType.TRON || inputsB64.size !in 1..VaultPolicy.MAX_INPUTS) throw WalletException("INVALID", "a vault round is 1 to 8 TRON transactions")
    val inputs = inputsB64.map { tronTransactionOnly(Envelope.unb64(it)) } // what is checked below is exactly what is signed
    var trx = 0L
    val owners = mutableSetOf<String>()
    for (d in inputs) {
      val tx = Tron.SigningInput.parseFrom(d).transaction
      if (tx.memo.isNotEmpty()) throw WalletException("INVALID", "a vault payout can't carry a note")
      when {
        tx.hasTransfer() -> {
          val t = tx.transfer
          if (t.amount <= 0 || t.amount > VaultPolicy.MAX_TRX_PER_ROUND_SUN) throw WalletException("INVALID", "a vault round may send at most 1,000 TRX")
          if (t.toAddress !in VaultPolicy.TRX_RECEIVERS) throw WalletException("INVALID", "TRX from the vault may only go to an address on the Vault's list")
          trx += t.amount
          owners += t.ownerAddress
        }
        tx.hasTransferTrc20Contract() -> {
          val t = tx.transferTrc20Contract
          if (t.contractAddress != FeePolicy.TRON_USDT || t.toAddress != VaultPolicy.HARDWARE_WALLET) {
            throw WalletException("INVALID", "USDT from the vault may only go to the hardware wallet")
          }
          owners += t.ownerAddress
        }
        else -> throw WalletException("INVALID", "a vault payout may only send TRX, or USDT to the hardware wallet")
      }
    }
    if (trx > VaultPolicy.MAX_TRX_PER_ROUND_SUN) throw WalletException("INVALID", "a vault round may send at most 1,000 TRX")
    if (owners.size != 1) throw WalletException("INVALID", "every payout must come from the same wallet")
    val owner = owners.first()
    if (VaultPolicy.VAULT.isEmpty() || owner != VaultPolicy.VAULT) throw WalletException("INVALID", "only the Vault can sign a payout round")
    val spent = vaultSpentToday()
    if (spent + trx > VaultPolicy.MAX_TRX_PER_DAY_SUN) {
      throw WalletException("INVALID", "the vault may send at most 1,000 TRX a day (${(VaultPolicy.MAX_TRX_PER_DAY_SUN - spent) / 1_000_000} TRX left today)")
    }
    withSecret(id, activity, "Approve the Vault payouts") { r ->
      val key = privateKey(r, c, account)
      if (c.deriveAddress(key) != owner) throw WalletException("INVALID", "this wallet is not the Vault")
      val signed = inputs.map { signOne(it, key, c) }
      // Counted when signed (even if it is never sent), so the limit can't be beaten by not reporting a send.
      main.set(VaultPolicy.SPENT_KEY, JSONObject().put("day", VaultPolicy.today()).put("sun", vaultSpentToday() + trx).toString())
      signed
    }
  }

  // MARK: Cosmos family (THORChain, Cosmos Hub, Osmosis, Injective …)

  /**
   * Signs a Cosmos SigningInput built without any key (src/tx.ts cosmosSendInput /
   * thorchainDepositInput). Protobuf mode needs the signer's public key, which the app never
   * has: it is added here after checking every message is sent by this wallet (SPEC §7.5).
   */
  fun signCosmos(id: String, coinValue: Int, inputB64: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    val c = coin(coinValue)
    if (c.blockchain() !in setOf(Blockchain.COSMOS, Blockchain.THORCHAIN, Blockchain.NATIVEINJECTIVE)) {
      throw WalletException("INVALID", "this network is not a Cosmos network")
    }
    val input = runCatching { Cosmos.SigningInput.parseFrom(Envelope.unb64(inputB64)) }.getOrElse { throw WalletException("INVALID", "bad input") }
    if (input.signingMode != Cosmos.SigningMode.Protobuf || !input.publicKey.isEmpty() || !input.privateKey.isEmpty() || input.messagesCount == 0) {
      throw WalletException("INVALID", "not a Cosmos transaction this wallet can sign")
    }
    // Only plain sends and THORChain sends / deposits. Checked before the prompt.
    for (m in input.messagesList) {
      when (m.messageOneofCase) {
        Cosmos.Message.MessageOneofCase.SEND_COINS_MESSAGE -> {}
        Cosmos.Message.MessageOneofCase.THORCHAIN_SEND_MESSAGE, Cosmos.Message.MessageOneofCase.THORCHAIN_DEPOSIT_MESSAGE ->
          if (c.blockchain() != Blockchain.THORCHAIN) throw WalletException("INVALID", "this kind of Cosmos message is not supported")
        else -> throw WalletException("INVALID", "this kind of Cosmos message is not supported")
      }
    }
    withSecret(id, activity, "Confirm the transaction") { r ->
      val key = privateKey(r, c, account)
      val own = c.deriveAddress(key)
      val ownData = AnyAddress(own, c).data()
      for (m in input.messagesList) {
        val fromWallet = when (m.messageOneofCase) {
          Cosmos.Message.MessageOneofCase.SEND_COINS_MESSAGE -> m.sendCoinsMessage.fromAddress == own
          Cosmos.Message.MessageOneofCase.THORCHAIN_SEND_MESSAGE -> m.thorchainSendMessage.fromAddress.toByteArray().contentEquals(ownData)
          Cosmos.Message.MessageOneofCase.THORCHAIN_DEPOSIT_MESSAGE -> m.thorchainDepositMessage.signer.toByteArray().contentEquals(ownData)
          else -> false
        }
        if (!fromWallet) throw WalletException("INVALID", "this transaction is not from this wallet")
      }
      val signed = input.toBuilder().setPublicKey(ByteString.copyFrom(key.getPublicKey(c).data())).build()
      signOne(signed.toByteArray(), key, c)
    }
  }

  // MARK: Network group 2 (XRP, Stellar, Polkadot, NEAR, TON, Aptos, Sui, Cardano)

  private val networkCoins = setOf(CoinType.XRP, CoinType.STELLAR, CoinType.POLKADOT, CoinType.NEAR, CoinType.TON, CoinType.APTOS, CoinType.SUI, CoinType.CARDANO)

  /**
   * A plain transfer on a group-2 network (and USDT-style jettons on TON). The shape
   * is checked before the prompt; the sender is checked and the wallet's public key
   * (and Cardano's change address) filled in here, below the app layer (SPEC §7).
   */
  fun signNetwork(id: String, coinValue: Int, inputB64: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    val c = coin(coinValue)
    if (c !in networkCoins) throw WalletException("INVALID", "this network can't be signed here")
    val data = runCatching { Envelope.unb64(inputB64) }.getOrElse { throw WalletException("INVALID", "bad input") }
    networkInput(data, c, null, null)
    withSecret(id, activity, "Confirm the transaction") { r ->
      val key = privateKey(r, c, account)
      val ready = networkInput(data, c, c.deriveAddress(key), key.getPublicKey(c).data())
      signOne(ready, key, c)
    }
  }

  /** Checks a group-2 input; with `own` (after the prompt) checks the sender and fills in the public key. */
  private fun networkInput(data: ByteArray, c: CoinType, own: String?, publicKey: ByteArray?): ByteArray {
    val unsupported = WalletException("INVALID", "not a transfer this wallet can sign")
    val notOwn = WalletException("INVALID", "this transaction is not from this wallet")
    val parsed = { block: () -> ByteArray -> runCatching(block).getOrElse { e -> if (e is WalletException) throw e else throw unsupported } }
    return parsed {
      when (c) {
        CoinType.XRP -> {
          val i = Ripple.SigningInput.parseFrom(data)
          if (!i.privateKey.isEmpty || !i.publicKey.isEmpty) throw unsupported
          if (i.rawJson.isNotEmpty()) {
            // Payments with a memo (THORChain swaps): XRP only, no flags, no other fields.
            if (i.operationOneofCase != Ripple.SigningInput.OperationOneofCase.OPERATIONONEOF_NOT_SET) throw unsupported
            val tx = JSONObject(i.rawJson)
            val allowed = setOf("TransactionType", "Account", "Destination", "Amount", "Fee", "Sequence", "LastLedgerSequence", "Flags", "Memos", "DestinationTag")
            if (!tx.keys().asSequence().all { it in allowed } || tx.optString("TransactionType") != "Payment" || tx.opt("Amount") !is String || tx.optInt("Flags", 0) != 0) throw unsupported
            if (own != null && tx.optString("Account") != own) throw notOwn
          } else {
            if (i.operationOneofCase != Ripple.SigningInput.OperationOneofCase.OP_PAYMENT ||
              i.opPayment.amountOneofCase != Ripple.OperationPayment.AmountOneofCase.AMOUNT) throw unsupported
            if (own != null && i.account != own) throw notOwn
          }
          if (publicKey == null) data else i.toBuilder().setPublicKey(ByteString.copyFrom(publicKey)).build().toByteArray()
        }
        CoinType.STELLAR -> {
          val i = Stellar.SigningInput.parseFrom(data)
          if (!i.privateKey.isEmpty) throw unsupported
          when (i.operationOneofCase) {
            Stellar.SigningInput.OperationOneofCase.OP_CREATE_ACCOUNT -> {}
            Stellar.SigningInput.OperationOneofCase.OP_PAYMENT ->
              if (i.opPayment.hasAsset() && (i.opPayment.asset.issuer.isNotEmpty() || i.opPayment.asset.alphanum4.isNotEmpty())) throw unsupported
            else -> throw unsupported
          }
          if (own != null && i.account != own) throw notOwn
          data
        }
        CoinType.POLKADOT -> {
          // No sender field: the signature itself names the wallet.
          val i = Polkadot.SigningInput.parseFrom(data)
          if (!i.privateKey.isEmpty || i.messageOneofCase != Polkadot.SigningInput.MessageOneofCase.BALANCE_CALL ||
            i.balanceCall.messageOneofCase != Polkadot.Balance.MessageOneofCase.TRANSFER) throw unsupported
          data
        }
        CoinType.NEAR -> {
          val i = NEAR.SigningInput.parseFrom(data)
          if (!i.privateKey.isEmpty || !i.publicKey.isEmpty || i.actionsCount != 1 || i.getActions(0).payloadCase != NEAR.Action.PayloadCase.TRANSFER) throw unsupported
          if (own != null && i.signerId != own) throw notOwn
          if (publicKey == null) data else i.toBuilder().setPublicKey(ByteString.copyFrom(publicKey)).build().toByteArray()
        }
        CoinType.TON -> {
          // The wallet contract is derived from the public key, so it is always this wallet's.
          val i = TheOpenNetwork.SigningInput.parseFrom(data)
          if (!i.privateKey.isEmpty || !i.publicKey.isEmpty || i.walletVersion != TheOpenNetwork.WalletVersion.WALLET_V4_R2 ||
            i.messagesCount != 1 || i.getMessages(0).stateInit.isNotEmpty()) throw unsupported
          val m = i.getMessages(0)
          when (m.payloadCase) {
            TheOpenNetwork.Transfer.PayloadCase.PAYLOAD_NOT_SET -> {}
            TheOpenNetwork.Transfer.PayloadCase.JETTON_TRANSFER -> if (m.jettonTransfer.customPayload.isNotEmpty()) throw unsupported
            else -> throw unsupported
          }
          if (publicKey == null) data else i.toBuilder().setPublicKey(ByteString.copyFrom(publicKey)).build().toByteArray()
        }
        CoinType.APTOS -> {
          val i = Aptos.SigningInput.parseFrom(data)
          if (!i.privateKey.isEmpty || i.anyEncoded.isNotEmpty() || i.transactionPayloadCase != Aptos.SigningInput.TransactionPayloadCase.TRANSFER) throw unsupported
          if (own != null && !i.sender.equals(own, ignoreCase = true)) throw notOwn
          data
        }
        CoinType.SUI -> {
          val i = Sui.SigningInput.parseFrom(data)
          if (!i.privateKey.isEmpty || i.transactionPayloadCase !in setOf(Sui.SigningInput.TransactionPayloadCase.PAY_SUI, Sui.SigningInput.TransactionPayloadCase.PAY_ALL_SUI)) throw unsupported
          if (own != null && !i.signer.equals(own, ignoreCase = true)) throw notOwn
          data
        }
        CoinType.CARDANO -> {
          // Like Bitcoin: change and every input are forced to the wallet's own address.
          val i = Cardano.SigningInput.parseFrom(data)
          if (i.privateKeyCount != 0 || !i.hasTransferMessage() || i.hasPlan() || i.hasRegisterStakingKey() || i.hasDelegate() || i.hasWithdraw() ||
            i.hasDeregisterStakingKey() || i.hasVoteDelegation() || i.extraOutputsCount != 0 || !i.auxiliaryData.isEmpty || i.utxosCount == 0) throw unsupported
          if (own == null) data else {
            val b = i.toBuilder()
            b.setTransferMessage(b.transferMessage.toBuilder().setChangeAddress(own))
            for (n in 0 until b.utxosCount) b.setUtxos(n, b.getUtxos(n).toBuilder().setAddress(own))
            b.build().toByteArray()
          }
        }
        else -> throw WalletException("INVALID", "this network can't be signed here")
      }
    }
  }

  // MARK: EVM gasless (EIP-7702 + EntryPoint 0.8)

  /** Foxsafe's EVM fee rule, compiled in on purpose: an app update can't change it. */
  object EvmFeePolicy {
    const val ENTRY_POINT = "0x4337084d9e255ff0702461cf8895ce9e3b5ff108"
    /** The only contract a wallet may be upgraded to (eth-infinitism Simple7702Account, audited). */
    const val DELEGATE = "0xe6Cae83BdE06E4c305530e199D7217f42808555B"
    const val FEE_WALLET = "0x4fe28082398c2ddf89c010785e9acd8604ea9607"
    val CHAINS: Map<Int, List<Long>> = mapOf(60 to listOf(1L), 20000714 to listOf(56L), 8453 to listOf(8453L, 84532L), 966 to listOf(137L), 10042221 to listOf(42161L), 10000070 to listOf(10L))
    val TOKENS: Map<Long, Map<String, Int>> = mapOf(
      1L to mapOf("0xdac17f958d2ee523a2206206994597c13d831ec7" to 6, "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48" to 6, "0x68749665ff8d2d112fa859aa293f07a622782f38" to 6),
      56L to mapOf("0x55d398326f99059ff775485246999027b3197955" to 18, "0x8ac76a51cc950d9822d68b83fe1ad97b32cd580d" to 18),
      8453L to mapOf("0x833589fcd6edb6e08f4c7c32d4f71b54bda02913" to 6),
      137L to mapOf("0xc2132d05d31c914a87c6611c10748aeb04b58e8f" to 6, "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359" to 6),
      42161L to mapOf("0xfd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9" to 6, "0xaf88d065e77c8cc2239327c5edb3a432268e5831" to 6),
      10L to mapOf("0x94b008aa00579c1307b0ef2c499ad98a8ce58e58" to 6, "0x01bff41798a0bcf287b996046ca68b395dbc1071" to 6, "0x0b2c639c533813f4aa9d7837caf62653d097ff85" to 6),
      84532L to mapOf("0x036cbd53842c5426634e7929541ec2318f3dcf7e" to 6),
    )
    /** Whole tokens: the cap for every stablecoin. */
    const val MAX_FEE_UNITS = 5
    /**
     * Tokens that are not worth a dollar have their own fee cap, in the token's smallest units
     * (chain id → contract → cap). Tether Gold: 1,500 units = 0.0015 XAUT (founder, 7 Dec 2026).
     */
    val FEE_CAPS: Map<Long, Map<String, String>> = mapOf(1L to mapOf("0x68749665ff8d2d112fa859aa293f07a622782f38" to "1500"))
    /** The most Foxsafe's fee may be for this token, in smallest units. */
    fun feeCap(chainId: Long, token: String, decimals: Int): BigInteger =
      FEE_CAPS[chainId]?.get(token)?.toBigInteger() ?: BigInteger.valueOf(MAX_FEE_UNITS.toLong()).multiply(BigInteger.TEN.pow(decimals))
    /**
     * For the app: the tokens THIS build takes the fee in (chain id → contracts, lowercase). The app offers a
     * token only when it is in this list, so an app update can't offer one an older build would refuse.
     */
    val feeTokens: Map<String, List<String>> get() = TOKENS.entries.associate { it.key.toString() to it.value.keys.sorted() }
  }

  /**
   * Signs a gasless EVM send with ONE prompt: the EntryPoint 0.8 operation and, on first use, the
   * EIP-7702 upgrade to the built-in Simple7702Account. Refuses unless the operation is exactly
   * [token.transfer(to, amount), token.transfer(Foxsafe, fee ≤ the token's cap)], sent by this wallet and paid for
   * by a paymaster (SPEC §7.3). [request] JSON: {token, to, amount, fee, upgradeNonce (-1 = upgraded)}.
   */
  fun signGaslessEvm(id: String, coinValue: Int, typedData: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "gasless transfer refused: $why")
    val c = coin(coinValue)
    val allowedChains = EvmFeePolicy.CHAINS[coinValue]
    if (c.blockchain() != Blockchain.ETHEREUM || allowedChains == null) throw bad("network")
    val td = JSONObject(typedData)
    val domain = td.getJSONObject("domain")
    val message = td.getJSONObject("message")
    val req = JSONObject(request)
    if (td.optString("primaryType") != "PackedUserOperation") throw bad("not a user operation")
    val chainId = domain.optString("chainId").toLongOrNull() ?: throw bad("chain")
    if (chainId !in allowedChains || domain.optString("verifyingContract").lowercase() != EvmFeePolicy.ENTRY_POINT ||
      domain.optString("name") != "ERC4337" || domain.optString("version") != "1") throw bad("not EntryPoint 0.8 on this network")
    val token = req.optString("token").lowercase()
    val decimals = EvmFeePolicy.TOKENS[chainId]?.get(token) ?: throw bad("this token can't pay the fee")
    val amount = req.optString("amount").toBigIntegerOrNull() ?: throw bad("amount")
    val fee = req.optString("fee").toBigIntegerOrNull() ?: throw bad("fee")
    val cap = EvmFeePolicy.feeCap(chainId, token, decimals)
    if (amount.signum() <= 0 || amount.bitLength() > 256 || fee.signum() <= 0 || fee > cap) throw bad("the fee is above the limit")
    val expected = gaslessCallData(addressWord(token), addressWord(req.optString("to")), word(amount), word(fee), addressWord(EvmFeePolicy.FEE_WALLET))
    if (message.optString("callData").lowercase() != expected) throw bad("the transaction is not exactly the payment plus Foxsafe's fee")
    if (message.optString("paymasterAndData").length < 42) throw bad("no paymaster: it would spend your own gas")
    val upgradeNonce = req.optLong("upgradeNonce", -1)
    val initCode = message.optString("initCode", "0x").lowercase()
    if (if (upgradeNonce >= 0) initCode != EvmFeePolicy.DELEGATE.lowercase() else initCode != "0x" && initCode.isNotEmpty()) throw bad("unexpected account upgrade")
    val sender = message.optString("sender").lowercase()
    run {
      val known = SendSummary.KNOWN_TOKENS["evm:$chainId"]?.get(token)
      val summary = SendSummary(true, SendSummary.networkName(c), known?.first, known?.second ?: decimals, token,
        amount = amount.toString(), to = req.optString("to").lowercase(), value = fee.toString())
      confirmSend(summary, activity, sendHint(req.optString("hint").ifEmpty { null }).first, feeIsToken = true, hint = req.optString("hint").ifEmpty { null })
    }

    withSecret(id, activity, "Confirm the transfer and its network fee") { r ->
      val key = privateKey(r, c, account)
      if (sender != c.deriveAddress(key).lowercase()) throw bad("not sent by this wallet")
      var sig = EthereumMessageSigner.signTypedMessage(key, typedData)
      if (!sig.startsWith("0x")) sig = "0x$sig"
      if (sig.length != 132) throw WalletException("CRYPTO", "signing failed")
      val out = JSONObject().put("signature", sig)
      if (upgradeNonce >= 0) {
        val a = JSONObject(
          Eip7702.signAuthorization(minimalBytes(chainId), EvmFeePolicy.DELEGATE, minimalBytes(upgradeNonce), hex(key.data()))
            ?: throw WalletException("CRYPTO", "upgrade signing failed"),
        )
        out.put("authorization", JSONObject().put("r", a.opt("r")).put("s", a.opt("s")).put("yParity", a.opt("yParity")))
      }
      out.toString()
    }
  }

  // MARK: Safe multi-sig owner signatures (EIP-712 SafeTx)

  /** Foxsafe's Safe signing rule, compiled in on purpose: an app update can't loosen it (SPEC §7.7). */
  private object SafePolicy {
    /** App coin → chain ids where this phone signs for Safe accounts (Sepolia and Base Sepolia for tests). */
    val CHAINS: Map<Int, List<Long>> = mapOf(
      60 to listOf(1L, 11155111L), 8453 to listOf(8453L, 84532L), 10042221 to listOf(42161L), 10000070 to listOf(10L),
      966 to listOf(137L), 20000714 to listOf(56L), 10009000 to listOf(43114L), 10000100 to listOf(100L),
    )
    /** The only contracts a Safe may delegatecall: Safe's official MultiSendCallOnly (1.4.1; 1.3.0 and its L2 address). */
    val BATCH_CONTRACTS = setOf("0x9641d764fc13c8b624c04430c7356c1c7c8102e2", "0x40a2accbd92bca938b02010e17a5b8929b49130d", "0xa1dabef33b3b82c7814b6d82a79e50f4ac44102b")
    /** Calls on the Safe itself that hand control of it to other code. */
    val BLOCKED_SELF_CALLS = listOf(
      "setGuard(address)", "setModuleGuard(address)", "enableModule(address)", "disableModule(address,address)",
      "setFallbackHandler(address)", "changeMasterCopy(address)", "setup(address[],uint256,address,bytes,address,address,uint256,address)",
    )
    val SAFE_TX_FIELDS = listOf(
      "to:address", "value:uint256", "data:bytes", "operation:uint8", "safeTxGas:uint256", "baseGas:uint256",
      "gasPrice:uint256", "gasToken:address", "refundReceiver:address", "nonce:uint256",
    )
    const val ZERO_ADDRESS = "0x0000000000000000000000000000000000000000"
  }

  /**
   * Signs ONE Safe transaction as an owner (EIP-712 `SafeTx`), after the fingerprint prompt. Refuses first unless:
   * the network is one Foxsafe supports for Safe, the domain is exactly {chainId, verifyingContract = this Safe},
   * there is no gas refund (gasPrice, gasToken, refundReceiver all zero), delegatecall goes only to Safe's
   * MultiSendCallOnly, and no call (also inside a batch) changes the Safe's guard, modules, fallback handler or
   * singleton. [request] JSON: {safe, chainId}. Returns JSON {signature (v = 27/28), signer}.
   */
  fun signSafe(id: String, coinValue: Int, typedData: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "Safe signature refused: $why")
    val c = coin(coinValue)
    val allowedChains = SafePolicy.CHAINS[coinValue]
    if (c.blockchain() != Blockchain.ETHEREUM || allowedChains == null) throw bad("network")
    val td = try { JSONObject(typedData) } catch (e: Exception) { throw bad("unreadable") }
    val req = try { JSONObject(request) } catch (e: Exception) { throw bad("unreadable") }
    val types = td.optJSONObject("types") ?: throw bad("unreadable")
    val domain = td.optJSONObject("domain") ?: throw bad("unreadable")
    val message = td.optJSONObject("message") ?: throw bad("unreadable")
    if (td.optString("primaryType") != "SafeTx") throw bad("not a Safe transaction")
    fun fields(name: String): List<String> {
      val a = types.optJSONArray(name) ?: return emptyList()
      return (0 until a.length()).map { val f = a.getJSONObject(it); "${f.optString("name")}:${f.optString("type")}" }
    }
    if (fields("SafeTx") != SafePolicy.SAFE_TX_FIELDS || fields("EIP712Domain").toSet() != setOf("chainId:uint256", "verifyingContract:address") ||
      types.keys().asSequence().toSet() != setOf("EIP712Domain", "SafeTx") || domain.keys().asSequence().toSet() != setOf("chainId", "verifyingContract")
    ) throw bad("not a Safe transaction")
    fun dec(o: JSONObject, k: String): String? {
      val v = o.opt(k) ?: return null
      val s = if (v is Number) BigInteger(v.toString()).toString() else v as? String ?: return null
      return if (s.isNotEmpty() && s.all { it in '0'..'9' }) s else null
    }
    val safe = req.optString("safe").lowercase()
    val chainId = dec(domain, "chainId")?.toLongOrNull()
    if (chainId == null || chainId != dec(req, "chainId")?.toLongOrNull() || chainId !in allowedChains) throw bad("wrong network")
    if (!isAddress(safe) || domain.optString("verifyingContract").lowercase() != safe) throw bad("not this Safe")
    if (dec(message, "gasPrice") != "0" || message.optString("gasToken").lowercase() != SafePolicy.ZERO_ADDRESS ||
      message.optString("refundReceiver").lowercase() != SafePolicy.ZERO_ADDRESS
    ) throw bad("gas refunds are not allowed")
    val to = message.optString("to").lowercase()
    val op = dec(message, "operation")?.toIntOrNull()
    if (!isAddress(to) || op == null || listOf("value", "nonce", "safeTxGas", "baseGas").any { dec(message, it) == null }) throw bad("unreadable")
    val dataHex = message.optString("data", "0x").lowercase()
    val data = if (dataHex == "0x") ByteArray(0) else if (dataHex.startsWith("0x")) unhex(dataHex.removePrefix("0x")) else null
    if (data == null) throw bad("unreadable data")
    safeCallProblem(to, op, data, safe, 0)?.let { throw bad(it) }

    withSecret(id, activity, "Approve this shared wallet transaction") { r ->
      val key = privateKey(r, c, account)
      val sig = unhex(EthereumMessageSigner.signTypedMessage(key, typedData).removePrefix("0x"))
      if (sig == null || sig.size != 65) throw WalletException("CRYPTO", "signing failed")
      if ((sig[64].toInt() and 0xff) < 27) sig[64] = (sig[64] + 27).toByte()
      JSONObject().put("signature", "0x" + hex(sig)).put("signer", c.deriveAddress(key)).toString()
    }
  }

  private fun isAddress(a: String) = a.length == 42 && a.startsWith("0x") && a.drop(2).all { it in '0'..'9' || it in 'a'..'f' }

  /** Why a call from a Safe is refused, or null when it may be signed. Batches (multiSend) are checked call by call. */
  private fun safeCallProblem(to: String, operation: Int, data: ByteArray, safe: String, depth: Int): String? {
    when (operation) {
      0 -> {
        if (to == safe && data.size >= 4) {
          val selector = data.copyOfRange(0, 4)
          for (sig in SafePolicy.BLOCKED_SELF_CALLS) {
            if (Hash.keccak256(sig.toByteArray()).copyOfRange(0, 4).contentEquals(selector)) return "it would change who controls this Safe (${sig.substringBefore('(')})"
          }
        }
        return null
      }
      1 -> {
        if (depth != 0 || to !in SafePolicy.BATCH_CONTRACTS) return "it hands control to another contract (delegatecall)"
        // multiSend(bytes): selector, offset, length, then packed [operation(1) to(20) value(32) length(32) data].
        if (data.size < 68 || !data.copyOfRange(0, 4).contentEquals(byteArrayOf(0x8d.toByte(), 0x80.toByte(), 0xff.toByte(), 0x0a))) return "unreadable batch"
        fun word(at: Int): Int? {
          if (at < 0 || at + 32 > data.size || (at until at + 24).any { data[it] != 0.toByte() }) return null
          var v = 0L
          for (k in at + 24 until at + 32) v = (v shl 8) or (data[k].toLong() and 0xff)
          return if (v > Int.MAX_VALUE) null else v.toInt()
        }
        val offset = word(4) ?: return "unreadable batch"
        val length = word(4 + offset) ?: return "unreadable batch"
        var i = 4 + offset + 32
        val end = i + length
        if (end > data.size) return "unreadable batch"
        while (i < end) {
          if (i + 85 > end) return "unreadable batch"
          val n = word(i + 53) ?: return "unreadable batch"
          if (i + 85 + n > end) return "unreadable batch"
          if (data[i].toInt() != 0) return "a batch step hands control to another contract"
          val innerTo = "0x" + hex(data.copyOfRange(i + 1, i + 21))
          safeCallProblem(innerTo, 0, data.copyOfRange(i + 85, i + 85 + n), safe, depth + 1)?.let { return it }
          i += 85 + n
        }
        return null
      }
      else -> return "unknown operation"
    }
  }

  // MARK: Polymarket (prediction markets on Polygon, SPEC §7.11)

  /** Foxsafe's Polymarket rule, compiled in on purpose: an app update can't loosen it (SPEC §7.11). Mirrors ios/WalletStore.swift. */
  object PolymarketPolicy {
    const val COIN = 966 // Polygon
    const val CHAIN_ID = "137"
    /**
     * Foxsafe's Polymarket builder code (bytes32, lowercase 0x…; public, from the founder's builder
     * profile, 16 Nov 2026). Every order must carry exactly this code, which earns Foxsafe's fee.
     */
    const val BUILDER_CODE = "0x200dd1f35b63047f5e80336dbc8ddffbf617fac25fc9a81ebd3168ca38ac4cb4"
    val ZERO32 = "0x" + "0".repeat(64)
    const val LOGIN_MESSAGE = "This message attests that I control the given wallet"
    const val PUSD = "0xc011a7e12a19f7b1f670d46f03b03f3342e82dfb"
    const val USDC_E = "0x2791bca1f2de4661ed88a30c99a7a9449aa84174"
    const val CONDITIONAL_TOKENS = "0x4d97dcd97ec945f40cf65f87097ace5ea0476045"
    const val POSITION_MANAGER = "0x006f54f7f9a22e0000cc2ab60031000000ae9fef"
    const val EXCHANGE_V2A = "0xe111180000d2663c0091e4f400237545b87b996b"
    const val EXCHANGE_V2B = "0xe2222d279d744050d28e00520010520000310f59"
    const val EXCHANGE_V3 = "0xe3333700ca9d93003f00f0f71f8515005f6c00aa"
    const val COLLATERAL_ADAPTER = "0xada100db00ca00073811820692005400218fce1f"
    const val NEG_RISK_COLLATERAL_ADAPTER = "0xada2005600dec949baf300f4c6120000bdb6eaab"
    const val PROTOCOL_V2_ROUTER = "0x12121212006e4cd160d18e3f00711da5c3372600"
    const val COLLATERAL_OFFRAMP = "0x2957922eb93258b93368531d39facca3b4dc5854"
    const val AUTO_REDEEM_OPERATOR = "0xa1200000d0002264c9a1698e001292d00e1b00af"
    const val BINARY_MODULE = "0x1000008dd9001b968442c1000017eae6e0da00ba"
    const val NEG_RISK_MODULE = "0x200000900045e3b6259600682756002200028933"
    /** Order domains: "version:verifyingContract". */
    val EXCHANGES = setOf("3:$EXCHANGE_V3", "2:$EXCHANGE_V2A", "2:$EXCHANGE_V2B")
    val APPROVE_SPENDERS = setOf(EXCHANGE_V2A, EXCHANGE_V2B, EXCHANGE_V3, COLLATERAL_ADAPTER, NEG_RISK_COLLATERAL_ADAPTER, PROTOCOL_V2_ROUTER, COLLATERAL_OFFRAMP)
    val CTF_OPERATORS = setOf(EXCHANGE_V2A, EXCHANGE_V2B, COLLATERAL_ADAPTER, NEG_RISK_COLLATERAL_ADAPTER, AUTO_REDEEM_OPERATOR, BINARY_MODULE, NEG_RISK_MODULE)
    val POSITION_OPERATORS = setOf(PROTOCOL_V2_ROUTER, EXCHANGE_V3, AUTO_REDEEM_OPERATOR)
    val REDEEM_CONTRACTS = setOf(COLLATERAL_ADAPTER, NEG_RISK_COLLATERAL_ADAPTER)
    // Function selectors: the first 4 bytes of keccak256(signature); test/polymarket.test.ts recomputes them.
    const val APPROVE = "095ea7b3" // approve(address,uint256)
    const val SET_APPROVAL_FOR_ALL = "a22cb465" // setApprovalForAll(address,bool)
    const val REDEEM_POSITIONS = "01b7037c" // redeemPositions(address,bytes32,bytes32,uint256[])
    const val REDEEM = "d217a3cc" // redeem(bytes31,uint256,uint256)
    const val TRANSFER = "a9059cbb" // transfer(address,uint256)
    const val UNWRAP = "8cc7104f" // unwrap(address,address,uint256)
    const val MAX_CALLS = 20
    const val MAX_DEADLINE_SECONDS = 3600L
    /** Largest order amount or pUSD move, in 6-decimal units (10^15 = 1,000,000,000.000000). */
    const val MAX_AMOUNT = 1_000_000_000_000_000L
    const val MAX_LABEL = 80
    val DOMAIN_FIELDS = listOf("name:string", "version:string", "chainId:uint256", "verifyingContract:address")
    val LOGIN_TYPES = mapOf(
      "EIP712Domain" to listOf("name:string", "version:string", "chainId:uint256"),
      "ClobAuth" to listOf("address:address", "timestamp:string", "nonce:uint256", "message:string"),
    )
    val ORDER_TYPES = mapOf(
      "EIP712Domain" to DOMAIN_FIELDS,
      "Order" to listOf(
        "salt:uint256", "maker:address", "signer:address", "tokenId:uint256", "makerAmount:uint256", "takerAmount:uint256",
        "side:uint8", "signatureType:uint8", "timestamp:uint256", "metadata:bytes32", "builder:bytes32",
      ),
      "TypedDataSign" to listOf("contents:Order", "name:string", "version:string", "chainId:uint256", "verifyingContract:address", "salt:bytes32"),
    )
    val BATCH_TYPES = mapOf(
      "EIP712Domain" to DOMAIN_FIELDS,
      "Batch" to listOf("wallet:address", "nonce:uint256", "deadline:uint256", "calls:Call[]"),
      "Call" to listOf("target:address", "value:uint256", "data:bytes"),
    )
  }

  /** A uint from typed data as a plain decimal string: a decimal string below 2^256, or a JSON whole number up to 2^53. */
  private fun pmUint(v: Any?): String? {
    val max53 = 1L shl 53
    return when (v) {
      is Boolean -> null
      is Int, is Long -> (v as Number).toLong().takeIf { it in 0..max53 }?.toString()
      is Double -> if (v >= 0 && v <= max53.toDouble() && v == Math.floor(v)) v.toLong().toString() else null
      is String -> {
        if (v.isEmpty() || v.length > 78 || !v.all { it in '0'..'9' }) return null
        val n = BigInteger(v)
        if (n.bitLength() > 256) null else n.toString()
      }
      else -> null
    }
  }

  private fun pmHex(v: Any?, bytes: Int?): String? {
    val s = (v as? String)?.lowercase() ?: return null
    if (!s.startsWith("0x")) return null
    val h = s.substring(2)
    if (h.length % 2 != 0 || !h.all { it in '0'..'9' || it in 'a'..'f' }) return null
    if (bytes != null && h.length != bytes * 2) return null
    return s
  }

  private fun pmAddress(v: Any?) = pmHex(v, 20)

  /** 6-decimal units as text: 5500000 → "5.5" (money: "5.50"). */
  private fun pmUnits(n: Long, money: Boolean): String {
    val whole = n / 1_000_000
    val frac = n % 1_000_000
    if (frac == 0L) return whole.toString()
    var f = frac.toString().padStart(6, '0').trimEnd('0')
    if (money && f.length == 1) f += "0"
    return "$whole.$f"
  }

  /**
   * The app's label (e.g. "Yes · Will X happen?") made safe for the prompt: control and invisible format
   * characters become spaces, spaces are collapsed, at most 80 characters (code points).
   */
  private fun pmLabel(v: Any?): String {
    val s = v as? String ?: return ""
    val out = mutableListOf<Int>()
    var i = 0
    while (i < s.length) {
      val cp = s.codePointAt(i)
      i += Character.charCount(cp)
      val t = Character.getType(cp)
      val c = if (t == Character.CONTROL.toInt() || t == Character.FORMAT.toInt() || t == Character.LINE_SEPARATOR.toInt() ||
        t == Character.PARAGRAPH_SEPARATOR.toInt()) ' '.code else cp
      if (c == ' '.code && (out.isEmpty() || out.last() == ' '.code)) continue
      out += c
    }
    val cut = out.take(PolymarketPolicy.MAX_LABEL).toMutableList()
    while (cut.isNotEmpty() && cut.last() == ' '.code) cut.removeAt(cut.size - 1)
    return String(cut.toIntArray(), 0, cut.size)
  }

  private sealed class PolymarketCall {
    object Setup : PolymarketCall()
    object Claim : PolymarketCall()
    class Move(val amount: Long) : PolymarketCall()
  }

  /** What one Deposit Wallet call does, or throws why it is refused. Calldata is decoded by hand, exact length. */
  private fun polymarketCall(target: String, data: ByteArray, own: String): PolymarketCall {
    fun bad(why: String) = WalletException("INVALID", "Polymarket signature refused: $why")
    val p = PolymarketPolicy
    if (data.size < 4) throw bad("a call Foxsafe does not allow")
    val selector = hex(data.copyOfRange(0, 4))
    fun word(i: Int): ByteArray? = if (4 + 32 * i + 32 <= data.size) data.copyOfRange(4 + 32 * i, 4 + 32 * i + 32) else null
    fun address(i: Int): String? {
      val w = word(i) ?: return null
      if ((0 until 12).any { w[it] != 0.toByte() }) return null
      return "0x" + hex(w.copyOfRange(12, 32))
    }
    fun small(i: Int): Long? {
      val w = word(i) ?: return null
      if ((0 until 25).any { w[it] != 0.toByte() }) return null // < 2^56, so a Long never overflows
      var v = 0L
      for (k in 25 until 32) v = (v shl 8) or (w[k].toLong() and 0xff)
      return v
    }
    fun size(words: Int) { if (data.size != 4 + 32 * words) throw bad("unreadable call") }
    when {
      target == p.PUSD && selector == p.APPROVE -> {
        size(2)
        if (address(0)?.let { it in p.APPROVE_SPENDERS } != true) throw bad("approval for an unknown spender")
        return PolymarketCall.Setup
      }
      (target == p.CONDITIONAL_TOKENS || target == p.POSITION_MANAGER) && selector == p.SET_APPROVAL_FOR_ALL -> {
        size(2)
        val allowed = if (target == p.CONDITIONAL_TOKENS) p.CTF_OPERATORS else p.POSITION_OPERATORS
        if (address(0)?.let { it in allowed } != true) throw bad("approval for an unknown operator")
        val flag = small(1)
        if (flag == null || flag > 1) throw bad("unreadable call")
        return PolymarketCall.Setup
      }
      target in p.REDEEM_CONTRACTS && selector == p.REDEEM_POSITIONS -> {
        // collateralToken, parentCollectionId, conditionId, offset (0x80), then indexSets: length + items.
        val offset = small(3)
        val n = small(4)
        if (offset != 128L || n == null || n !in 1L..256L) throw bad("unreadable call")
        size(5 + n.toInt())
        if (address(0) != p.PUSD) throw bad("redeem with another collateral")
        if (word(1)!!.any { it != 0.toByte() }) throw bad("redeem of a nested position")
        return PolymarketCall.Claim
      }
      target == p.PROTOCOL_V2_ROUTER && selector == p.REDEEM -> {
        size(3)
        if (word(0)!![31] != 0.toByte()) throw bad("unreadable call") // bytes31: last byte is padding
        val outcome = small(1)
        if (outcome == null || outcome > 1) throw bad("redeem of an unknown outcome")
        return PolymarketCall.Claim
      }
      target == p.PUSD && selector == p.TRANSFER -> {
        size(2)
        if (address(0) != own) throw bad("a transfer to someone else")
        val amount = small(1)
        if (amount == null || amount > p.MAX_AMOUNT) throw bad("amount too large")
        return PolymarketCall.Move(amount)
      }
      target == p.COLLATERAL_OFFRAMP && selector == p.UNWRAP -> {
        size(3)
        if (address(0) != p.USDC_E) throw bad("unwrap to another token")
        if (address(1) != own) throw bad("unwrap to someone else")
        val amount = small(2)
        if (amount == null || amount > p.MAX_AMOUNT) throw bad("amount too large")
        return PolymarketCall.Move(amount)
      }
      else -> throw bad("a call Foxsafe does not allow")
    }
  }

  /**
   * Signs ONE Polymarket EIP-712 message, after the fingerprint prompt. Refuses first unless the coin is Polygon,
   * every chainId is 137 and it is exactly one of (SPEC §7.11):
   * - kind "login": Polymarket's CLOB login (ClobAuth) for this wallet's own address,
   * - kind "order": a Deposit Wallet order (ERC-7739 TypedDataSign over Order, signatureType 3) on one of the
   *   three CTF exchanges, maker = signer = the deposit wallet, Foxsafe's builder code,
   * - kind "batch": a Deposit Wallet batch (1–20 calls, no POL, deadline within an hour) of only the allowed
   *   approvals, redeems, and moves of pUSD / USDC.e to this wallet's own address.
   * What is signed is rebuilt here from the checked values, so two JSON readers can't disagree about it.
   * [request] JSON: {kind, depositWallet?, label?}. Returns JSON {signature (v = 27/28), signer, prompt}.
   */
  fun signPolymarket(id: String, coinValue: Int, typedData: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "Polymarket signature refused: $why")
    if (coinValue != PolymarketPolicy.COIN) throw bad("wrong network")
    val c = coin(coinValue)
    // This wallet's own address, from the public addresses stored with it (no secret needed).
    val stored = load(id).optJSONObject("addresses")?.optJSONObject(account.toString())
    val own = (stored?.optString(coinValue.toString())?.ifEmpty { null } ?: stored?.optString("60")?.ifEmpty { null })?.lowercase()
    if (own == null || pmAddress(own) == null) throw bad("this wallet has no Polygon address")
    val (json, prompt) = polymarketCheck(typedData, request, own, System.currentTimeMillis() / 1000)

    withSecret(id, activity, prompt) { r ->
      val key = privateKey(r, c, account)
      val signer = c.deriveAddress(key)
      if (signer.lowercase() != own) throw bad("not this wallet")
      val sig = unhex(EthereumMessageSigner.signTypedMessage(key, json).removePrefix("0x"))
      if (sig == null || sig.size != 65) throw WalletException("CRYPTO", "signing failed")
      if ((sig[64].toInt() and 0xff) < 27) sig[64] = (sig[64] + 27).toByte()
      JSONObject().put("signature", "0x" + hex(sig)).put("signer", signer).put("prompt", prompt).toString()
    }
  }

  /**
   * The Polymarket rule itself (no keys, no storage): checks [typedData] against [request] for the wallet [own]
   * (lowercase 0x address) at time [now] (unix seconds). Returns the canonical JSON to sign and the prompt.
   */
  internal fun polymarketCheck(typedData: String, request: String, own: String, now: Long): Pair<String, String> {
    fun bad(why: String) = WalletException("INVALID", "Polymarket signature refused: $why")
    val p = PolymarketPolicy
    val td = try { JSONObject(typedData) } catch (e: Exception) { throw bad("unreadable") }
    val req = try { JSONObject(request) } catch (e: Exception) { throw bad("unreadable") }
    val types = td.optJSONObject("types") ?: throw bad("unreadable")
    val domain = td.optJSONObject("domain") ?: throw bad("unreadable")
    val message = td.optJSONObject("message") ?: throw bad("unreadable")
    val primary = td.opt("primaryType") as? String ?: throw bad("unreadable")
    fun fields(name: String): List<String> {
      val a = types.optJSONArray(name) ?: return emptyList()
      return (0 until a.length()).map { val f = a.optJSONObject(it); "${f?.opt("name") as? String ?: ""}:${f?.opt("type") as? String ?: ""}" }
    }
    fun keys(o: JSONObject) = o.keys().asSequence().toSet()
    fun typesAre(want: Map<String, List<String>>) = keys(types) == want.keys && want.all { fields(it.key) == it.value }
    fun typesJson(t: Map<String, List<String>>) = JSONObject().apply {
      for ((name, list) in t) put(name, JSONArray(list.map { f -> JSONObject().put("name", f.substringBefore(':')).put("type", f.substringAfter(':')) }))
    }
    fun str(o: JSONObject, k: String) = o.opt(k) as? String
    if (pmUint(domain.opt("chainId")) != p.CHAIN_ID) throw bad("wrong network")

    val canonical = JSONObject().put("primaryType", primary)
    val prompt: String
    when (req.opt("kind") as? String ?: "") {
      "login" -> {
        if (primary != "ClobAuth" || !typesAre(p.LOGIN_TYPES) || keys(domain) != setOf("name", "version", "chainId") ||
          str(domain, "name") != "ClobAuthDomain" || str(domain, "version") != "1" ||
          keys(message) != setOf("address", "timestamp", "nonce", "message")
        ) throw bad("not a Polymarket login")
        if (str(message, "message") != p.LOGIN_MESSAGE) throw bad("the login message is not Polymarket's")
        val address = pmAddress(message.opt("address"))
        if (address == null || address != own) throw bad("the login is not for this wallet")
        val ts = str(message, "timestamp")
        val nonce = pmUint(message.opt("nonce"))
        if (ts == null || ts.length !in 1..20 || !ts.all { it in '0'..'9' } || nonce == null) throw bad("unreadable")
        canonical.put("types", typesJson(p.LOGIN_TYPES))
        canonical.put("domain", JSONObject().put("name", "ClobAuthDomain").put("version", "1").put("chainId", p.CHAIN_ID))
        canonical.put("message", JSONObject().put("address", address).put("timestamp", ts).put("nonce", nonce).put("message", p.LOGIN_MESSAGE))
        prompt = "Sign in to Polymarket"
      }
      "order" -> {
        val ct = message.opt("contents") as? JSONObject
        if (primary != "TypedDataSign" || !typesAre(p.ORDER_TYPES) || keys(domain) != setOf("name", "version", "chainId", "verifyingContract") ||
          str(domain, "name") != "Polymarket CTF Exchange" ||
          keys(message) != setOf("contents", "name", "version", "chainId", "verifyingContract", "salt") ||
          ct == null || keys(ct) != p.ORDER_TYPES.getValue("Order").map { it.substringBefore(':') }.toSet()
        ) throw bad("not a Polymarket order")
        val version = str(domain, "version")
        val exchange = pmAddress(domain.opt("verifyingContract"))
        if (version == null || exchange == null || "$version:$exchange" !in p.EXCHANGES) throw bad("not a Polymarket exchange")
        if (str(message, "name") != "DepositWallet" || str(message, "version") != "1" || pmHex(message.opt("salt"), 32) != p.ZERO32) {
          throw bad("not a deposit wallet order")
        }
        if (pmUint(message.opt("chainId")) != p.CHAIN_ID) throw bad("wrong network")
        val wallet = pmAddress(req.opt("depositWallet"))
        if (wallet == null || pmAddress(message.opt("verifyingContract")) != wallet || pmAddress(ct.opt("maker")) != wallet ||
          pmAddress(ct.opt("signer")) != wallet
        ) throw bad("not your deposit wallet")
        if (pmUint(ct.opt("signatureType")) != "3") throw bad("wrong signature type")
        val side = pmUint(ct.opt("side"))
        if (side != "0" && side != "1") throw bad("wrong side")
        val makerS = pmUint(ct.opt("makerAmount"))
        val takerS = pmUint(ct.opt("takerAmount"))
        val maker = makerS?.toLongOrNull()
        val taker = takerS?.toLongOrNull()
        if (maker == null || taker == null || maker <= 0 || taker <= 0 || maker > p.MAX_AMOUNT || taker > p.MAX_AMOUNT) throw bad("bad amount")
        val builder = pmHex(ct.opt("builder"), 32)
        if (builder == null || builder != (if (p.BUILDER_CODE.isEmpty()) p.ZERO32 else p.BUILDER_CODE.lowercase())) throw bad("wrong builder code")
        val salt = pmUint(ct.opt("salt"))
        val tokenId = pmUint(ct.opt("tokenId"))
        val timestamp = pmUint(ct.opt("timestamp"))
        val metadata = pmHex(ct.opt("metadata"), 32)
        if (salt == null || tokenId == null || timestamp == null || metadata == null) throw bad("unreadable")
        canonical.put("types", typesJson(p.ORDER_TYPES))
        canonical.put("domain", JSONObject().put("name", "Polymarket CTF Exchange").put("version", version).put("chainId", p.CHAIN_ID).put("verifyingContract", exchange))
        canonical.put(
          "message", JSONObject()
            .put(
              "contents", JSONObject().put("salt", salt).put("maker", wallet).put("signer", wallet).put("tokenId", tokenId)
                .put("makerAmount", makerS).put("takerAmount", takerS).put("side", side).put("signatureType", "3")
                .put("timestamp", timestamp).put("metadata", metadata).put("builder", builder),
            )
            .put("name", "DepositWallet").put("version", "1").put("chainId", p.CHAIN_ID).put("verifyingContract", wallet).put("salt", p.ZERO32),
        )
        var text = if (side == "0") {
          val tenths = (maker * 1000 + taker / 2) / taker // price in tenths of a cent
          val price = if (tenths % 10 == 0L) (tenths / 10).toString() else "${tenths / 10}.${tenths % 10}"
          "Buy ${pmUnits(taker, false)} shares for up to $${pmUnits(maker, true)} (${price}¢ each)"
        } else {
          "Sell ${pmUnits(maker, false)} shares for at least $${pmUnits(taker, true)}"
        }
        val label = pmLabel(req.opt("label"))
        if (label.isNotEmpty()) text += " · $label"
        prompt = text
      }
      "batch" -> {
        if (primary != "Batch" || !typesAre(p.BATCH_TYPES) || keys(domain) != setOf("name", "version", "chainId", "verifyingContract") ||
          str(domain, "name") != "DepositWallet" || str(domain, "version") != "1" ||
          keys(message) != setOf("wallet", "nonce", "deadline", "calls")
        ) throw bad("not a deposit wallet batch")
        val wallet = pmAddress(req.opt("depositWallet"))
        if (wallet == null || pmAddress(domain.opt("verifyingContract")) != wallet || pmAddress(message.opt("wallet")) != wallet) {
          throw bad("not your deposit wallet")
        }
        val nonce = pmUint(message.opt("nonce"))
        val deadlineS = pmUint(message.opt("deadline"))
        if (nonce == null || deadlineS == null) throw bad("unreadable")
        val deadline = deadlineS.toLongOrNull()
        if (deadline == null || deadline > now + p.MAX_DEADLINE_SECONDS) throw bad("the deadline is more than an hour away")
        val calls = message.opt("calls") as? JSONArray
        if (calls == null || calls.length() !in 1..p.MAX_CALLS) throw bad("a batch has 1 to 20 calls")
        var setup = false
        var claim = false
        var moves = false
        var moved = 0L
        val out = JSONArray()
        for (k in 0 until calls.length()) {
          val call = calls.opt(k) as? JSONObject ?: throw bad("unreadable call")
          val target = pmAddress(call.opt("target"))
          val value = pmUint(call.opt("value"))
          val dataHex = pmHex(call.opt("data"), null)
          if (keys(call) != setOf("target", "value", "data") || target == null || value == null || dataHex == null) throw bad("unreadable call")
          if (value != "0") throw bad("a call sends POL")
          when (val what = polymarketCall(target, unhex(dataHex.substring(2))!!, own)) {
            is PolymarketCall.Setup -> setup = true
            is PolymarketCall.Claim -> claim = true
            is PolymarketCall.Move -> { moves = true; moved += what.amount }
          }
          out.put(JSONObject().put("target", target).put("value", "0").put("data", dataHex))
        }
        canonical.put("types", typesJson(p.BATCH_TYPES))
        canonical.put("domain", JSONObject().put("name", "DepositWallet").put("version", "1").put("chainId", p.CHAIN_ID).put("verifyingContract", wallet))
        canonical.put("message", JSONObject().put("wallet", wallet).put("nonce", nonce).put("deadline", deadlineS).put("calls", out))
        val parts = mutableListOf<String>()
        if (setup) parts += "Set up Predictions"
        if (claim) parts += "Claim winnings"
        if (moves) parts += "Move $${pmUnits(moved, true)} to your Foxsafe wallet"
        prompt = parts.joinToString(" · ")
      }
      else -> throw bad("unknown kind")
    }
    return Pair(canonical.toString(), prompt)
  }

  // MARK: TRON multisig (account permissions)

  /** Foxsafe's TRON multisig rule, compiled in on purpose (SPEC §7.8). */
  private object TronMultisigPolicy {
    const val TRANSFER = 1L
    const val TRIGGER = 31L
    const val PERMISSION_UPDATE = 46L
    /** USDT and USDC on TRON: the only tokens a multisig send may move. */
    val TOKENS = setOf("TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t", "TEkxiTehnzSmSe2XqrBj4w32RUN966rdz8")
    /** The active permission may only send TRX (1) and call token contracts (31); never change permissions (46). */
    val ACTIVE_OPERATIONS = ByteArray(32).also { it[0] = 0x02; it[3] = 0x80.toByte() }
    const val MAX_FEE_LIMIT_SUN = 100_000_000L
    const val MAX_EXPIRY_MS = 24L * 3_600_000 + 10 * 60_000
  }

  /** A minimal protobuf reader (varint and length-delimited fields only). Value: Long or ByteArray. */
  private object PB {
    fun read(d: ByteArray): List<Pair<Int, Any>>? {
      var i = 0
      val out = mutableListOf<Pair<Int, Any>>()
      fun varint(): Long? {
        var r = 0L
        var shift = 0
        while (i < d.size) {
          val x = d[i].toInt() and 0xff
          i++
          if (shift > 63) return null
          r = r or ((x and 0x7f).toLong() shl shift)
          if (x and 0x80 == 0) return r
          shift += 7
        }
        return null
      }
      while (i < d.size) {
        val key = varint() ?: return null
        val field = (key ushr 3).toInt()
        when ((key and 7L).toInt()) {
          0 -> out.add(field to (varint() ?: return null))
          2 -> {
            val n = varint() ?: return null
            if (n < 0 || n > d.size - i) return null
            out.add(field to d.copyOfRange(i, i + n.toInt()))
            i += n.toInt()
          }
          else -> return null
        }
      }
      return out
    }
    fun ints(f: List<Pair<Int, Any>>, n: Int): List<Long> = f.filter { it.first == n }.mapNotNull { it.second as? Long }
    fun bytes(f: List<Pair<Int, Any>>, n: Int): List<ByteArray> = f.filter { it.first == n }.mapNotNull { it.second as? ByteArray }
    /** Only these fields, each at most once unless repeated (protobuf keeps the LAST copy, which could hide what is signed). */
    fun only(f: List<Pair<Int, Any>>, allowed: Set<Int>, repeated: Set<Int> = emptySet()): Boolean {
      val seen = mutableSetOf<Int>()
      for ((k, _) in f) {
        if (k !in allowed) return false
        if (k !in repeated && !seen.add(k)) return false
      }
      return true
    }
  }

  /**
   * Signs ONE TRON multisig transaction (SHA-256 of protobuf Transaction.raw, the txID) after the fingerprint prompt.
   * Refused first unless it is exactly a "send" (TRX, or USDT/USDC transfer(to, amount), from `account`, Permission_id
   * `permissionId` 2–9, fee limit ≤ 100 TRX) or a "setup" (AccountPermissionUpdate of `account`: owner and one active
   * permission with exactly `owners`, weight 1, and `threshold`; active only allowed to send). A setup is also refused
   * after the prompt if this phone's account is not an owner. Always one contract, no extra signers, expiry ≤ 24 h.
   * [request] JSON: {kind, account, permissionId, owners?, threshold?}. Returns JSON {signature, signer, txID}.
   */
  fun signTronMultisig(id: String, rawDataHex: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "TRON multisig refused: $why")
    val P = TronMultisigPolicy
    val raw = unhex(rawDataHex.removePrefix("0x").lowercase()) ?: throw bad("unreadable")
    val top = PB.read(raw) ?: throw bad("unreadable")
    val req = try { JSONObject(request) } catch (e: Exception) { throw bad("unreadable") }
    val kind = req.optString("kind")
    val accountBytes = Base58.decode(req.optString("account"))
    if (accountBytes == null || accountBytes.size != 21 || accountBytes[0] != 0x41.toByte()) throw bad("unreadable")
    if (!PB.only(top, setOf(1, 3, 4, 8, 11, 14, 18), repeated = setOf(11))) throw bad("extra parts in the transaction")
    val now = System.currentTimeMillis()
    val exp = PB.ints(top, 8).firstOrNull() ?: throw bad("expired or expires too late")
    if (exp <= now || exp > now + P.MAX_EXPIRY_MS) throw bad("expired or expires too late")
    val contracts = PB.bytes(top, 11)
    if (contracts.size != 1) throw bad("not one contract")
    val c = PB.read(contracts[0]) ?: throw bad("not one contract")
    val any = PB.bytes(c, 2).firstOrNull()?.let { PB.read(it) } ?: throw bad("not one contract")
    if (!PB.only(c, setOf(1, 2, 5)) || !PB.only(any, setOf(1, 2))) throw bad("not one contract")
    val type = PB.ints(c, 1).firstOrNull() ?: throw bad("not one contract")
    val url = PB.bytes(any, 1).firstOrNull()?.let { String(it, Charsets.UTF_8) } ?: throw bad("not one contract")
    val value = PB.bytes(any, 2).firstOrNull()?.let { PB.read(it) } ?: throw bad("not one contract")
    val permissionId = PB.ints(c, 5).firstOrNull() ?: 0L
    if (!(PB.bytes(value, 1).firstOrNull()?.contentEquals(accountBytes) ?: false)) throw bad("not from this account")
    var setupOwners: List<String> = emptyList()

    when (kind) {
      "send" -> {
        val want = req.optLong("permissionId", -1)
        if (want !in 2..9 || permissionId != want) throw bad("wrong permission")
        when (type) {
          P.TRANSFER -> {
            val to = PB.bytes(value, 2).firstOrNull()
            val amount = PB.ints(value, 3).firstOrNull() ?: 0L
            if (url != "type.googleapis.com/protocol.TransferContract" || !PB.only(value, setOf(1, 2, 3)) || to == null || to.size != 21 || to[0] != 0x41.toByte() || amount <= 0) throw bad("not a TRX transfer")
          }
          P.TRIGGER -> {
            val token = PB.bytes(value, 2).firstOrNull()
            val data = PB.bytes(value, 4).firstOrNull()
            val ok = url == "type.googleapis.com/protocol.TriggerSmartContract" && PB.only(value, setOf(1, 2, 4)) && token != null && Base58.encode(token) in P.TOKENS &&
              data != null && data.size == 68 && data.copyOfRange(0, 4).contentEquals(byteArrayOf(0xa9.toByte(), 0x05, 0x9c.toByte(), 0xbb.toByte())) &&
              (4 until 16).all { data[it] == 0.toByte() } && (36 until 68).any { data[it] != 0.toByte() }
            if (!ok) throw bad("not a USDT or USDC transfer")
            if ((PB.ints(top, 18).firstOrNull() ?: 0L) > P.MAX_FEE_LIMIT_SUN) throw bad("fee limit above 100 TRX")
          }
          else -> throw bad("only sends are allowed")
        }
      }
      "setup" -> {
        if (type != P.PERMISSION_UPDATE || url != "type.googleapis.com/protocol.AccountPermissionUpdateContract" || permissionId != 0L || !PB.only(value, setOf(1, 2, 4), repeated = setOf(4))) throw bad("not a permission setup")
        val arr = req.optJSONArray("owners") ?: throw bad("owners or approvals")
        val owners = (0 until arr.length()).map { arr.getString(it) }
        val threshold = req.optLong("threshold", 0)
        if (owners.size !in 2..5 || owners.toSet().size != owners.size || threshold < 1 || threshold > owners.size) throw bad("owners or approvals")
        val ownerBytes = owners.map { o -> Base58.decode(o)?.takeIf { it.size == 21 && it[0] == 0x41.toByte() } ?: throw bad("owner address") }
        fun check(perm: ByteArray?, wantType: Long, wantId: Long, name: String, ops: ByteArray?): Boolean {
          val p = perm?.let { PB.read(it) } ?: return false
          if (!PB.only(p, setOf(1, 2, 3, 4, 6, 7), repeated = setOf(7))) return false
          if ((PB.ints(p, 1).firstOrNull() ?: 0L) != wantType || (PB.ints(p, 2).firstOrNull() ?: 0L) != wantId) return false
          if (!(PB.bytes(p, 3).firstOrNull()?.contentEquals(name.toByteArray()) ?: false) || PB.ints(p, 4).firstOrNull() != threshold) return false
          val o = PB.bytes(p, 6).firstOrNull()
          if (if (ops == null) o != null else o == null || !o.contentEquals(ops)) return false
          val keys = PB.bytes(p, 7).map { PB.read(it) ?: return false }
          if (keys.size != ownerBytes.size) return false
          return keys.zip(ownerBytes).all { (k, want) -> PB.only(k, setOf(1, 2)) && (PB.bytes(k, 1).firstOrNull()?.contentEquals(want) ?: false) && PB.ints(k, 2).firstOrNull() == 1L }
        }
        val actives = PB.bytes(value, 4)
        if (!check(PB.bytes(value, 2).firstOrNull(), 0, 0, "owner", null) || actives.size != 1 || !check(actives[0], 2, 2, "active", P.ACTIVE_OPERATIONS)) throw bad("the permissions are not the ones you confirmed")
        setupOwners = owners
      }
      else -> throw bad("unknown kind")
    }

    withSecret(id, activity, if (kind == "setup") "Turn this TRON account into a shared account" else "Approve this shared TRON payment") { r ->
      val key = privateKey(r, CoinType.TRON, account)
      val me = CoinType.TRON.deriveAddress(key)
      if (kind == "setup" && me !in setupOwners) throw bad("this phone's account is not an owner: it would lose control")
      val digest = Hash.sha256(raw)
      val sig = key.sign(digest, Curve.SECP256K1) ?: throw WalletException("CRYPTO", "signing failed")
      if (sig.size != 65) throw WalletException("CRYPTO", "signing failed")
      JSONObject().put("signature", hex(sig)).put("signer", me).put("txID", hex(digest)).toString()
    }
  }

  // MARK: dApp signatures (SPEC §7.9)

  /**
   * Foxsafe's dApp signing rule, compiled in on purpose: an app update can't loosen it (SPEC §7.9). Every dApp
   * request (in-app browser or WalletConnect) is signed by one of the five functions below, never by an open
   * "sign anything" call. Mirrors ios/WalletStore.swift.
   */
  private object DappPolicy {
    const val MAX_MESSAGE_BYTES = 16_384
    /** Characters that hide or reorder text on screen (bidi overrides, zero-width marks, BOM). */
    val HIDDEN = setOf(0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2060, 0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF)
    /** TRON contract types a dApp may ask for. Never AccountPermissionUpdate (46): it hands the account to another key. */
    val TRON_CONTRACTS: Map<Long, String> = mapOf(
      1L to "TransferContract", 2L to "TransferAssetContract", 4L to "VoteWitnessContract", 13L to "WithdrawBalanceContract",
      31L to "TriggerSmartContract", 54L to "FreezeBalanceV2Contract", 55L to "UnfreezeBalanceV2Contract",
      56L to "WithdrawExpireUnfreezeContract", 57L to "DelegateResourceContract", 58L to "UnDelegateResourceContract",
      59L to "CancelAllUnfreezeV2Contract",
    )
    const val MAX_TRON_EXPIRY_MS = 24L * 3_600_000 + 10 * 60_000
    val TOKEN_PROGRAMS = listOf("TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA", "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb")
    /** Permit2 batch permits: several tokens at (near) the maximum amount is the classic one-signature drain. */
    val PERMIT2_BATCHES = setOf("PermitBatch", "PermitBatchTransferFrom", "PermitBatchWitnessTransferFrom")
    /** EIP-712 messages that only Foxsafe's own signing functions may sign, never a dApp (primary types; domain names, lowercase). */
    val OWN_PRIMARY_TYPES = setOf("PackedUserOperation", "TypedDataSign", "Batch", "ClobAuth")
    val OWN_DOMAIN_NAMES = setOf("erc4337", "depositwallet", "clobauthdomain", "polymarket ctf exchange")
    val HUGE: BigInteger = BigInteger.ONE.shiftLeft(159)
  }

  private class DappRequest(val origin: String, val address: String, val chainId: Long?, val txID: String?)

  private fun dappRequest(json: String): DappRequest? {
    val r = try { JSONObject(json) } catch (e: Exception) { return null }
    val origin = r.optString("origin").lowercase()
    val address = r.optString("address")
    if (origin.isEmpty() || origin.contains('/') || address.isEmpty()) return null
    return DappRequest(origin, address, dappNumber(r.opt("chainId")), r.optString("txID").lowercase().ifEmpty { null })
  }

  /** A number written as a JSON number, a decimal string or a 0x hex string. */
  private fun dappNumber(v: Any?): Long? {
    if (v is Boolean) return null
    if (v is Number) return v.toLong()
    val s = (v as? String)?.lowercase()?.trim() ?: return null
    if (s.isEmpty()) return null
    return if (s.startsWith("0x")) s.drop(2).toLongOrNull(16) else s.toLongOrNull()
  }

  private fun dappBig(v: Any?): BigInteger? {
    if (v is Boolean) return null
    if (v is Number) return BigInteger(v.toString())
    val s = (v as? String)?.lowercase()?.trim() ?: return null
    return try { if (s.startsWith("0x")) BigInteger(s.drop(2), 16) else BigInteger(s) } catch (e: Exception) { null }
  }

  /**
   * The bytes as readable text, or null: valid UTF-8, at most 16 KB, no control characters except line breaks and tabs,
   * nothing that hides or reorders text. Hashes, transactions and other binary blobs are never "messages".
   */
  private fun dappText(bytes: ByteArray): String? {
    if (bytes.isEmpty() || bytes.size > DappPolicy.MAX_MESSAGE_BYTES) return null
    val s = try {
      Charsets.UTF_8.newDecoder()
        .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
        .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
        .decode(java.nio.ByteBuffer.wrap(bytes)).toString()
    } catch (e: Exception) { return null }
    var i = 0
    while (i < s.length) {
      val v = s.codePointAt(i)
      if (v < 0x20 && v != 0x0A && v != 0x0D && v != 0x09) return null
      if (v == 0x7F || v in 0x80..0x9F || v in DappPolicy.HIDDEN) return null
      i += Character.charCount(v)
    }
    return s
  }

  /**
   * EIP-4361 (Ethereum) / Sign-In With Solana text: "<domain> wants you to sign in with your … account:\n<address>".
   * If the text is one, its domain must be the site asking and its address the signing account.
   */
  private fun signInProblem(text: String, req: DappRequest, caseSensitive: Boolean): String? {
    val lines = text.split("\n").map { it.trimEnd('\r') }
    val first = lines.firstOrNull() ?: return null
    val at = first.indexOf(" wants you to sign in with your ")
    if (at < 0) return null
    var domain = first.substring(0, at).lowercase()
    for (scheme in listOf("https://", "http://")) if (domain.startsWith(scheme)) domain = domain.removePrefix(scheme)
    if (domain != req.origin) return "this sign-in is for $domain, not the site asking (${req.origin})"
    val address = lines.getOrNull(1)?.trim() ?: ""
    val same = if (caseSensitive) address == req.address else address.lowercase() == req.address.lowercase()
    if (!same) return "this sign-in is for another account"
    val chainLine = lines.firstOrNull { it.startsWith("Chain ID: ") }
    if (chainLine != null && (req.chainId == null || dappNumber(chainLine.removePrefix("Chain ID: ").trim()) != req.chainId)) return "this sign-in is for another network"
    return null
  }

  /** A uint value at or above 2^159: an "unlimited" amount. Unreadable counts as unlimited. */
  private fun isHugeAmount(v: Any?): Boolean {
    val n = dappBig(v) ?: return true
    return n >= DappPolicy.HUGE
  }

  /** Why typed data from a dApp is refused, or null. */
  private fun typedDataProblem(td: JSONObject, req: DappRequest): String? {
    val primary = td.optString("primaryType")
    val types = td.optJSONObject("types")
    val domain = td.optJSONObject("domain")
    val message = td.optJSONObject("message")
    if (primary.isEmpty() || types == null || !types.has(primary) || domain == null || message == null) return "unreadable"
    if (primary == "SafeTx") return "a Safe transaction: open it in Foxsafe's shared wallet screen"
    // Messages only Foxsafe's own screens may sign (signGaslessEvm, signPolymarket): from a site they could move
    // the tokens of a wallet upgraded for fee-free sends, or a Polymarket deposit wallet.
    if (primary in DappPolicy.OWN_PRIMARY_TYPES || domain.optString("name").lowercase() in DappPolicy.OWN_DOMAIN_NAMES) {
      return "only Foxsafe's own screens can sign this kind of message"
    }
    if (domain.has("chainId")) {
      if (req.chainId == null || dappNumber(domain.opt("chainId")) != req.chainId) return "it is for another network"
    } else if (domain.has("verifyingContract")) {
      return "it names a contract but no network"
    }
    if (primary in DappPolicy.PERMIT2_BATCHES) {
      val items = message.optJSONArray("details") ?: message.optJSONArray("permitted") ?: JSONArray()
      val huge = (0 until items.length()).any { isHugeAmount(items.optJSONObject(it)?.opt("amount")) }
      if (items.length() >= 2 && huge) return "it gives unlimited use of several of your tokens at once"
    }
    if (primary == "OrderComponents") {
      val offerer = message.optString("offerer").lowercase()
      val consideration = message.optJSONArray("consideration") ?: JSONArray()
      val paid = (0 until consideration.length()).any { consideration.optJSONObject(it)?.optString("recipient")?.lowercase() == offerer }
      if (!paid) return "it lists your items and you get nothing back"
    }
    return null
  }

  private fun dappSignedOut(sig: String): String {
    val bytes = unhex(sig.removePrefix("0x").lowercase())
    if (bytes == null || bytes.size != 65) throw WalletException("CRYPTO", "signing failed")
    if ((bytes[64].toInt() and 0xff) < 27) bytes[64] = (bytes[64] + 27).toByte()
    return "0x" + hex(bytes)
  }

  /**
   * A readable message from a dApp: EVM `personal_sign` (EIP-191) or a TRON message (TRON's V2 prefix). [messageHex] is
   * the exact bytes. Refused before the prompt unless the bytes are readable text and, for a sign-in message, the
   * domain is the site asking and the address this account. [request]: {origin, address, chainId?}. Returns the signature hex.
   */
  fun signDappMessage(id: String, coinValue: Int, messageHex: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "signature refused: $why")
    val c = coin(coinValue)
    if (c.blockchain() != Blockchain.ETHEREUM && c.blockchain() != Blockchain.TRON) throw bad("network")
    val req = dappRequest(request) ?: throw bad("unreadable")
    val bytes = unhex(messageHex.lowercase().removePrefix("0x")) ?: throw bad("unreadable")
    val text = dappText(bytes) ?: throw bad("Foxsafe can only sign readable text, not hidden data")
    if (AgentProof.isProofText(text)) throw AgentProof.refused()
    if (XmtpIdentity.isIdentityText(text)) throw XmtpIdentity.refused()
    signInProblem(text, req, c.blockchain() == Blockchain.TRON)?.let { throw bad(it) }
    withSecret(id, activity, "Sign a message for ${req.origin}") { r ->
      val key = privateKey(r, c, account)
      if (c.deriveAddress(key).lowercase() != req.address.lowercase()) throw bad("not the connected account")
      if (c.blockchain() == Blockchain.TRON) dappSignedOut(TronMessageSigner.signMessage(key, text))
      else dappSignedOut(EthereumMessageSigner.signMessage(key, "0x" + hex(bytes)))
    }
  }

  /**
   * EIP-712 typed data from a dApp (`eth_signTypedData_v4`). Refused before the prompt if it is for another network,
   * names a contract without a network, is a Safe transaction, or matches a known drainer pattern (typedDataProblem).
   * [request]: {origin, address, chainId}. Returns the signature hex (v = 27/28).
   */
  fun signDappTypedData(id: String, coinValue: Int, typedData: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "signature refused: $why")
    val c = coin(coinValue)
    if (c.blockchain() != Blockchain.ETHEREUM) throw bad("network")
    val req = dappRequest(request)?.takeIf { it.chainId != null } ?: throw bad("unreadable")
    val td = try { JSONObject(typedData) } catch (e: Exception) { throw bad("unreadable") }
    typedDataProblem(td, req)?.let { throw bad(it) }
    withSecret(id, activity, "Sign for ${req.origin}") { r ->
      val key = privateKey(r, c, account)
      if (c.deriveAddress(key).lowercase() != req.address.lowercase()) throw bad("not the connected account")
      dappSignedOut(EthereumMessageSigner.signTypedMessage(key, typedData))
    }
  }

  /**
   * An EVM transaction a dApp asked to send, as a Trust Wallet Core SigningInput built without a key. Refused before
   * the prompt unless: the chain id is the connected network, it is a plain or EIP-1559 transaction (no account
   * abstraction, no EIP-7702 delegation of the account), and it is a value transfer or a contract call / deployment.
   * [request]: {origin, address, chainId}. Returns the SigningOutput (base64).
   */
  fun signDappEvm(id: String, coinValue: Int, inputB64: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "transaction refused: $why")
    val c = coin(coinValue)
    if (c.blockchain() != Blockchain.ETHEREUM) throw bad("network")
    val req = dappRequest(request) ?: throw bad("unreadable")
    val want = req.chainId ?: throw bad("unreadable")
    val data = try { Envelope.unb64(inputB64) } catch (e: Exception) { throw bad("unreadable") }
    val input = try { Ethereum.SigningInput.parseFrom(data) } catch (e: Exception) { throw bad("unreadable") }
    val chainBytes = input.chainId.toByteArray()
    if (chainBytes.size > 8 || BigInteger(1, chainBytes).toLong() != want) throw bad("it is for another network")
    val mode = input.txMode
    if ((mode != Ethereum.TransactionMode.Legacy && mode != Ethereum.TransactionMode.Enveloped) || input.hasEip7702Authorization() ||
      input.userOperationOneofCase != Ethereum.SigningInput.UserOperationOneofCase.USEROPERATIONONEOF_NOT_SET || !input.privateKey.isEmpty
    ) throw bad("it would turn your account into a smart account or use another signer")
    when (input.transaction.transactionOneofCase) {
      Ethereum.Transaction.TransactionOneofCase.TRANSFER -> if (input.toAddress.isEmpty()) throw bad("no receiver")
      Ethereum.Transaction.TransactionOneofCase.CONTRACT_GENERIC -> {}
      else -> throw bad("unsupported transaction")
    }
    confirmSend(SendSummary.read(listOf(data), c, null), activity, sendHint(dappHint(request)).first, site = req.origin, hint = dappHint(request))
    withSecret(id, activity, "Confirm the transaction for ${req.origin}") { r ->
      val key = privateKey(r, c, account)
      if (c.deriveAddress(key).lowercase() != req.address.lowercase()) throw bad("not the connected account")
      signOne(data, key, c)
    }
  }

  private class SolanaIx(val program: Int, val accounts: List<Int>, val data: ByteArray)
  private class SolanaTx(val signaturesAt: Int, val messageAt: Int, val requiredSigners: Int, val keys: List<ByteArray>, val instructions: List<SolanaIx>)

  /** Reads a serialized Solana transaction (legacy or v0): signature slots, header, static keys, instructions. */
  private fun solanaTransaction(b: ByteArray): SolanaTx? {
    var i = 0
    fun compact(): Int? {
      var v = 0
      var shift = 0
      while (i < b.size && shift <= 14) {
        val x = b[i].toInt() and 0xff
        i++
        v = v or ((x and 0x7f) shl shift)
        if (x and 0x80 == 0) return v
        shift += 7
      }
      return null
    }
    fun take(n: Int): ByteArray? {
      if (n < 0 || i + n > b.size) return null
      val out = b.copyOfRange(i, i + n)
      i += n
      return out
    }
    val sigCount = compact() ?: return null
    val signaturesAt = i
    take(sigCount * 64) ?: return null
    val messageAt = i
    if (i >= b.size) return null
    if (b[i].toInt() and 0x80 != 0) {
      if (b[i].toInt() and 0x7f != 0) return null // only v0
      i++
    }
    val header = take(3) ?: return null
    val n = compact() ?: return null
    if (n <= 0) return null
    val keys = (0 until n).map { take(32) ?: return null }
    if ((header[0].toInt() and 0xff) != sigCount || sigCount > n) return null
    take(32) ?: return null
    val ixCount = compact() ?: return null
    val instructions = (0 until ixCount).map {
      val p = take(1) ?: return null
      val ac = compact() ?: return null
      val accounts = take(ac) ?: return null
      val dl = compact() ?: return null
      val data = take(dl) ?: return null
      val program = p[0].toInt() and 0xff
      if (program >= n) return null // a program id is always a static key
      SolanaIx(program, accounts.map { it.toInt() and 0xff }, data)
    }
    return SolanaTx(signaturesAt, messageAt, sigCount, keys, instructions)
  }

  /** Instructions that take control of this account or its tokens. */
  private fun solanaProblem(tx: SolanaTx, me: ByteArray): String? {
    val system = ByteArray(32)
    val tokens = DappPolicy.TOKEN_PROGRAMS.mapNotNull { Base58.decodeNoCheck(it) }
    fun key(idx: Int): ByteArray? = tx.keys.getOrNull(idx)
    for (ix in tx.instructions) {
      val program = tx.keys[ix.program]
      if (program.contentEquals(system) && ix.data.size >= 4) {
        val kind = (0 until 4).fold(0L) { acc, k -> acc or ((ix.data[k].toLong() and 0xff) shl (8 * k)) }
        val first = ix.accounts.firstOrNull()
        if ((kind == 1L || kind == 10L) && first != null && key(first)?.contentEquals(me) == true) return "it hands your account to a program"
      }
      if (tokens.any { it.contentEquals(program) } && ix.data.firstOrNull() == 6.toByte() && ix.accounts.size >= 2 && key(ix.accounts[1])?.contentEquals(me) == true) {
        return "it hands one of your token accounts to someone else"
      }
    }
    return null
  }

  /**
   * A Solana message or a transaction a dApp built. [kind] "message": readable text only, sign-in domain checked;
   * returns {signature}. [kind] "transaction": the whole serialized transaction (legacy or v0); refused before the
   * prompt unless this account is one of its required signers, and if any instruction hands this account to a program
   * (System Assign) or hands one of its token accounts to someone else (Token SetAuthority by this account).
   * [request]: {origin, address}. Returns {signature (base58), transaction (base64, our signature filled in)}.
   */
  fun signDappSolana(id: String, kind: String, payloadB64: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "Solana signature refused: $why")
    val req = dappRequest(request) ?: throw bad("unreadable")
    val me = Base58.decodeNoCheck(req.address)?.takeIf { it.size == 32 } ?: throw bad("unreadable")
    val payload = try { Envelope.unb64(payloadB64) } catch (e: Exception) { throw bad("unreadable") }
    val tx = payload.copyOf()
    var signAt: Int? = null
    var message = payload
    when (kind) {
      "message" -> {
        val text = dappText(payload) ?: throw bad("Foxsafe can only sign readable text, not hidden data")
        if (AgentProof.isProofText(text)) throw AgentProof.refused()
        if (XmtpIdentity.isIdentityText(text)) throw XmtpIdentity.refused()
        signInProblem(text, req, true)?.let { throw bad(it) }
      }
      "transaction" -> {
        val parsed = solanaTransaction(tx) ?: throw bad("unreadable transaction")
        val idx = parsed.keys.indexOfFirst { it.contentEquals(me) }
        if (idx < 0 || idx >= parsed.requiredSigners) throw bad("this account doesn't sign it")
        solanaProblem(parsed, me)?.let { throw bad(it) }
        signAt = parsed.signaturesAt + idx * 64
        message = tx.copyOfRange(parsed.messageAt, tx.size)
      }
      else -> throw bad("unknown kind")
    }
    withSecret(id, activity, if (kind == "message") "Sign a message for ${req.origin}" else "Confirm the transaction for ${req.origin}") { r ->
      val key = privateKey(r, CoinType.SOLANA, account)
      if (!key.publicKeyEd25519.data().contentEquals(me)) throw bad("not the connected account")
      val sig = key.sign(message, Curve.ED25519) ?: throw WalletException("CRYPTO", "signing failed")
      if (sig.size != 64) throw WalletException("CRYPTO", "signing failed")
      val out = JSONObject().put("signature", Base58.encodeNoCheck(sig))
      signAt?.let { at ->
        System.arraycopy(sig, 0, tx, at, 64)
        out.put("transaction", Envelope.b64(tx))
      }
      out.toString()
    }
  }

  // XMTP chat sign-in texts (SPEC §7.15, build 23)

  /**
   * XMTP ties a chat identity to an Ethereum address with a readable text the wallet signs ("XMTP : Authenticate to
   * inbox …", e.g. "- Grant messaging access to app (ID: <device key>)"). A site that gets it signed adds its own device to
   * the user's chat identity, then reads and writes their messages. The dApp signers refuse every such text, anywhere and
   * in any case. Mirrors ios/WalletStore.swift and src/xmtpIdentity.ts.
   */
  private object XmtpIdentity {
    /** Lowercase. */
    val MARKERS = listOf("xmtp : authenticate to inbox", "xmtp.org/signatures", "xmtp : create identity", "xmtp : enable identity")

    fun refused() = WalletException("INVALID", "signature refused: this is an XMTP chat sign-in, and signing it would let the site read and send your chat messages. Foxsafe never signs it for a site")

    fun isIdentityText(text: String): Boolean {
      val low = text.lowercase()
      return MARKERS.any { low.contains(it) }
    }
  }

  // AI agent connect proof (SPEC §7.14, build 23)

  /**
   * The text Foxsafe's server (mcp.thefoxsafe.com, proofMessage) checks to know the phone owns the addresses an AI agent
   * connects to. Only signAgentProof signs it, building it here; the dApp signers refuse any text that contains it, so a
   * site can't get it signed for an attacker's pairing. Mirrors ios/WalletStore.swift.
   */
  private object AgentProof {
    const val SITE = "mcp.thefoxsafe.com"
    /** Lowercase; refused anywhere in a dApp message, in any case. */
    const val MARKER = "connect an ai agent to this wallet"
    private val PAIRING_CHARS = ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-").toSet()

    fun refused() = WalletException("INVALID", "signature refused: this text can only be signed from Foxsafe's own AI agents screen")

    fun text(pairingId: String, address: String): String =
      listOf("Foxsafe: connect an AI agent to this wallet.", "", "Address: $address", "Code: $pairingId", "Site: $SITE", "",
        "Signing this is free and moves no money.").joinToString("\n")

    /** "pr_" and 22 of A–Z a–z 0–9 _ - (checked by hand: a regex "$" also matches before a final line break). */
    fun isPairingId(s: String): Boolean = s.length == 25 && s.startsWith("pr_") && s.drop(3).all { it in PAIRING_CHARS }

    fun isProofText(text: String): Boolean = text.lowercase().contains(MARKER)
  }

  /**
   * Proves to Foxsafe's server that this account is the wallet an AI agent connects to: signs AgentProof.text for the
   * account's own address and [pairingId], built here (the app never passes text). EVM (any EVM coin) and TRON:
   * EIP-191 personal_sign / TRON message V2, 0x signature with v = 27/28. Solana (501): ed25519 over the UTF-8 bytes,
   * base58. Refused before the prompt unless the coin is one of these and [pairingId] is valid. Returns {address, signature}.
   */
  fun signAgentProof(id: String, coinValue: Int, pairingId: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "agent proof refused: $why")
    val c = coin(coinValue)
    val chain = c.blockchain()
    if (chain != Blockchain.ETHEREUM && chain != Blockchain.TRON && chain != Blockchain.SOLANA) throw bad("network")
    if (!AgentProof.isPairingId(pairingId)) throw bad("unreadable code")
    withSecret(id, activity, "Connect an AI agent") { r ->
      val key = privateKey(r, c, account)
      val address = c.deriveAddress(key)
      val text = AgentProof.text(pairingId, address)
      val signature = when (chain) {
        Blockchain.SOLANA -> {
          val sig = key.sign(text.toByteArray(Charsets.UTF_8), Curve.ED25519) ?: throw WalletException("CRYPTO", "signing failed")
          if (sig.size != 64) throw WalletException("CRYPTO", "signing failed")
          Base58.encodeNoCheck(sig)
        }
        Blockchain.TRON -> dappSignedOut(TronMessageSigner.signMessage(key, text))
        else -> dappSignedOut(EthereumMessageSigner.signMessage(key, "0x" + hex(text.toByteArray(Charsets.UTF_8))))
      }
      JSONObject().put("address", address).put("signature", signature).toString()
    }
  }

  /**
   * A TRON transaction a dApp built ([rawDataHex] = protobuf Transaction.raw; the signature is over its SHA-256, the
   * txID). Refused before the prompt unless it is exactly one contract of an allowed type (never a permission change),
   * from this account, with the normal permission (multisig goes through signTronMultisig), no extra signers or scripts,
   * expiring within 24 h, and — when request.txID is given — that txID. [request]: {origin, address, txID?}.
   * Returns {signature, txID}.
   */
  fun signDappTron(id: String, rawDataHex: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "TRON transaction refused: $why")
    val req = dappRequest(request) ?: throw bad("unreadable")
    val raw = unhex(rawDataHex.removePrefix("0x").lowercase()) ?: throw bad("unreadable")
    val top = PB.read(raw) ?: throw bad("unreadable")
    val accountBytes = Base58.decode(req.address)
    if (accountBytes == null || accountBytes.size != 21 || accountBytes[0] != 0x41.toByte()) throw bad("unreadable")
    if (!PB.only(top, setOf(1, 3, 4, 8, 10, 11, 14, 18), repeated = setOf(11))) throw bad("extra signers or scripts in the transaction")
    val now = System.currentTimeMillis()
    val exp = PB.ints(top, 8).firstOrNull() ?: throw bad("expired or expires too late")
    if (exp <= now || exp > now + DappPolicy.MAX_TRON_EXPIRY_MS) throw bad("expired or expires too late")
    val contracts = PB.bytes(top, 11)
    if (contracts.size != 1) throw bad("not one contract")
    val c = PB.read(contracts[0]) ?: throw bad("not one contract")
    val any = PB.bytes(c, 2).firstOrNull()?.let { PB.read(it) } ?: throw bad("not one contract")
    if (!PB.only(c, setOf(1, 2, 3, 4, 5)) || !PB.only(any, setOf(1, 2))) throw bad("not one contract")
    val type = PB.ints(c, 1).firstOrNull() ?: throw bad("not one contract")
    val url = PB.bytes(any, 1).firstOrNull()?.let { String(it, Charsets.UTF_8) } ?: throw bad("not one contract")
    val value = PB.bytes(any, 2).firstOrNull()?.let { PB.read(it) } ?: throw bad("not one contract")
    val name = DappPolicy.TRON_CONTRACTS[type]
    if (name == null || url != "type.googleapis.com/protocol.$name") {
      throw bad(if (type == 46L) "it would hand control of your account to another key" else "this kind of TRON transaction isn't allowed")
    }
    if ((PB.ints(c, 5).firstOrNull() ?: 0L) != 0L) throw bad("it uses a shared-account permission")
    if (!(PB.bytes(value, 1).firstOrNull()?.contentEquals(accountBytes) ?: false)) throw bad("not from this account")
    val digest = Hash.sha256(raw)
    if (req.txID != null && req.txID != hex(digest)) throw bad("the transaction is not the one shown")
    confirmSend(
      SendSummary.tronRaw(type, PB.bytes(value, 2).firstOrNull(), PB.ints(value, 3).firstOrNull(), PB.bytes(value, 2).firstOrNull(),
        if (type == 31L) PB.ints(value, 3).firstOrNull() ?: 0L else 0L, PB.bytes(value, 4).firstOrNull()),
      activity, sendHint(dappHint(request)).first, site = req.origin, hint = dappHint(request),
    )
    withSecret(id, activity, "Confirm the transaction for ${req.origin}") { r ->
      val key = privateKey(r, CoinType.TRON, account)
      if (CoinType.TRON.deriveAddress(key) != req.address) throw bad("not the connected account")
      val sig = key.sign(digest, Curve.SECP256K1) ?: throw WalletException("CRYPTO", "signing failed")
      if (sig.size != 65) throw WalletException("CRYPTO", "signing failed")
      JSONObject().put("signature", hex(sig)).put("txID", hex(digest)).toString()
    }
  }

  // MARK: Solana gasless (Pimlico paymaster pays SOL fees and rent)

  /** Foxsafe's Solana fee rule, compiled in on purpose: an app update can't change it. */
  private object SolanaFeePolicy {
    const val FEE_WALLET = "3DvVfRtM2SR49P6zkdA59g78BYsjXtnaKgvaUK1CPMnj"
    val TOKENS: Map<String, Int> = mapOf("Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB" to 6, "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v" to 6)
    const val MAX_FEE_UNITS = 5L
    const val TOKEN_PROGRAM = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
    const val ATA_PROGRAM = "ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL"
    const val SYSTEM_PROGRAM = "11111111111111111111111111111111"
    const val COMPUTE_BUDGET_PROGRAM = "ComputeBudget111111111111111111111111111111"
  }

  /**
   * Signs a gasless Solana send with ONE prompt. The message is rebuilt here from the user's choices
   * (layout in server/src/gasless/solana/message.ts) and must match the server's byte for byte. The
   * paymaster is only the fee payer; the user is a read-only signer (SPEC §7.4).
   */
  fun signGaslessSolana(id: String, messageB64: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "gasless transfer refused: $why")
    val message = Envelope.unb64(messageB64)
    val req = JSONObject(request)
    val mint = req.optString("mint")
    val to = req.optString("to")
    val feePayer = req.optString("feePayer")
    val blockhash = req.optString("blockhash")
    val decimals = SolanaFeePolicy.TOKENS[mint] ?: throw bad("this token can't pay the fee")
    val amount = req.optString("amount").toBigIntegerOrNull() ?: throw bad("amount")
    val fee = req.optString("fee").toBigIntegerOrNull() ?: throw bad("fee")
    val cap = BigInteger.valueOf(SolanaFeePolicy.MAX_FEE_UNITS).multiply(BigInteger.TEN.pow(decimals))
    if (amount.signum() <= 0 || amount.bitLength() > 64 || fee.signum() <= 0 || fee > cap) throw bad("the fee is above 5")
    val cuLimit = req.optString("computeUnitLimit").toLongOrNull() ?: throw bad("compute budget")
    val cuPrice = req.optString("computeUnitPrice").toBigIntegerOrNull() ?: throw bad("compute budget")
    if (cuLimit !in 0..1_400_000 || cuPrice.signum() < 0 || cuPrice > BigInteger.valueOf(10_000_000)) throw bad("compute budget")
    for (k in listOf(to, feePayer, blockhash)) if (Base58.decodeNoCheck(k)?.size != 32) throw bad("address")
    val toIsTokenAccount = req.optBoolean("toIsTokenAccount")
    val createRecipient = req.optBoolean("createRecipient")
    if (toIsTokenAccount && createRecipient) throw bad("inconsistent receiver")

    run {
      val known = SendSummary.KNOWN_TOKENS["solana"]?.get(mint)
      val summary = SendSummary(true, SendSummary.networkName(CoinType.SOLANA), known?.first, known?.second ?: decimals.toInt(), mint,
        amount = amount.toString(), to = to, value = fee.toString())
      confirmSend(summary, activity, sendHint(req.optString("hint").ifEmpty { null }).first, feeIsToken = true, hint = req.optString("hint").ifEmpty { null })
    }
    withSecret(id, activity, "Confirm the transfer and its network fee") { r ->
      val key = privateKey(r, CoinType.SOLANA, account)
      val user = CoinType.SOLANA.deriveAddress(key)
      if (feePayer == user || feePayer == SolanaFeePolicy.FEE_WALLET) throw bad("the paymaster can't be you or Foxsafe")
      val userAta = SolanaAddress(user).defaultTokenAddress(mint) ?: throw bad("token accounts")
      val feeAta = SolanaAddress(SolanaFeePolicy.FEE_WALLET).defaultTokenAddress(mint) ?: throw bad("token accounts")
      val destination = if (toIsTokenAccount) to else SolanaAddress(to).defaultTokenAddress(mint) ?: throw bad("token accounts")
      if (destination == userAta || destination == feeAta) throw bad("receiver")
      val expected = gaslessSolanaMessage(
        feePayer, user, mint, decimals, userAta, destination, if (createRecipient) to else null, feeAta,
        req.optBoolean("createFeeAccount"), amount.toLong(), fee.toLong(), blockhash, cuLimit.toInt(), cuPrice.toLong(),
      )
      if (!expected.contentEquals(message)) throw bad("the transaction is not exactly the payment plus Foxsafe's fee")
      val sig = key.sign(message, Curve.ED25519) ?: throw WalletException("CRYPTO", "signing failed")
      if (sig.size != 64) throw WalletException("CRYPTO", "signing failed")
      Base58.encodeNoCheck(sig)
    }
  }

  // PAX Gold on Solana (the rule itself is in GoldSwap.kt)

  /** The owner's token account for a mint, under the mint's own token program (PAX Gold is a Token-2022 mint). */
  fun goldSwapAccount(owner: String, mint: String): String? = runCatching {
    val a = SolanaAddress(owner)
    if (mint == GoldSwap.PAXG) a.token2022Address(mint) else a.defaultTokenAddress(mint)
  }.getOrNull()?.ifEmpty { null }

  /**
   * The rule's verdict on a message, WITHOUT a screen, an unlock or any key: the same `GoldSwap.check` the signing
   * call runs. The app uses it before Review ("would this phone sign it?") so it carries no copy of the rule;
   * the self-test runs the shared test vectors through it. Returns JSON {ok, why?} plus what the bytes say.
   */
  fun goldSwapCheck(messageB64: String, request: String): String {
    val out = JSONObject().put("ok", false)
    try {
      val message = Envelope.unb64(messageB64)
      val req = JSONObject(request)
      val c = GoldSwap.check(message, req.optString("direction"), req.optString("stable"), req.optString("balanceBefore"), ::goldSwapAccount)
      out.put("ok", true).put("direction", if (c.buy) "buy" else "sell").put("first", c.first).put("stable", if (c.stable == GoldSwap.USDC) "USDC" else "USDT")
        .put("user", c.user).put("amount", c.amount.toString()).put("minimum", c.minimum.toString()).put("fee", c.fee.toString()).put("level", c.level)
    } catch (r: GoldSwap.Refused) {
      out.put("why", r.why)
    } catch (e: Exception) {
      out.put("why", "unreadable")
    }
    return out.toString()
  }

  /**
   * Signs ONE swap between USDC or USDT and PAX Gold with ONE unlock. `messageB64` is the v0 message the app built
   * from Jupiter's answer, with the two placeholders where the one-time helper key and its account go.
   * Order of work: check every byte (GoldSwap.check) → the secure screen, drawn from those bytes → the unlock →
   * make the helper key from the system's random source → write it and its account over the placeholders →
   * sign with this account's key and with the helper key → the helper key is destroyed. No call returns the
   * helper key before signing, and its secret never leaves this function.
   * `request` JSON (advisory): {direction: "buy"|"sell", stable: "USDC"|"USDT", balanceBefore, hint}.
   * Returns JSON {message (base64, final), userSignature, helperSignature, helperKey} (base58).
   */
  fun signGoldSwapSolana(id: String, messageB64: String, request: String, account: Int, activity: FragmentActivity?): String = synchronized(lock) {
    fun bad(why: String) = WalletException("INVALID", "gold swap refused: $why")
    val message = runCatching { Envelope.unb64(messageB64) }.getOrNull() ?: throw bad("unreadable")
    val req = runCatching { JSONObject(request) }.getOrNull() ?: throw bad("unreadable")
    if (GoldSwap.entriesHashNow() != GoldSwap.ENTRIES_HASH) throw bad("the compiled address list is damaged")
    // The library's account derivation must give the known account (entry 5) before anything is derived with it.
    if (goldSwapAccount(GoldSwap.FEE_WALLET, GoldSwap.USDC) != GoldSwap.ENTRIES[5]) throw bad("token accounts can't be derived on this phone")
    val checked = try {
      GoldSwap.check(message, req.optString("direction"), req.optString("stable"), req.optString("balanceBefore"), ::goldSwapAccount)
    } catch (r: GoldSwap.Refused) {
      throw bad(r.why)
    }
    // For this account: first against the public address stored with the wallet (no secret needed), so a message
    // for another wallet is refused before any screen; then again against the key itself, after the unlock.
    // (Accounts whose Solana address is not stored are decided by the key alone, below.)
    val stored = load(id).optJSONObject("addresses")?.optJSONObject(account.toString())?.optString("501")?.ifEmpty { null }
    if (stored != null && stored != checked.user) throw bad("not this account")
    val hint = req.optString("hint").ifEmpty { null }
    val colour = runCatching { SendSummary.BUTTON_COLOURS[JSONObject(hint ?: "{}").optString("color")] }.getOrNull()
    for (screen in GoldSwap.screens(checked, sendHint(hint).first, colour)) {
      if (!SecureSendScreen.confirm(activity, screen)) throw WalletException("INVALID", "send cancelled")
    }
    withSecret(id, activity, if (checked.buy) "Confirm buying gold" else "Confirm selling gold") { r ->
      val key = privateKey(r, CoinType.SOLANA, account)
      if (CoinType.SOLANA.deriveAddress(key) != checked.user) throw bad("not this account")
      // The one-time helper key: random, used for these two signatures only; its bytes are never copied out.
      val helper = PrivateKey()
      val helperKey = helper.getPublicKeyEd25519().data()
      val helperAddress = Base58.encodeNoCheck(helperKey)
      if (helperKey.size != 32 || helperAddress == checked.user || helperAddress == checked.feePayer || helperAddress == GoldSwap.FEE_WALLET) throw bad("helper account")
      val helperAccount = goldSwapAccount(helperAddress, checked.payMint)?.let { Base58.decodeNoCheck(it) } ?: throw bad("helper account")
      if (helperAccount.size != 32) throw bad("helper account")
      val signed = message.copyOf()
      helperKey.copyInto(signed, checked.keyOffset)
      helperAccount.copyInto(signed, checked.accountOffset)
      val userSignature = key.sign(signed, Curve.ED25519) ?: throw WalletException("CRYPTO", "signing failed")
      val helperSignature = helper.sign(signed, Curve.ED25519) ?: throw WalletException("CRYPTO", "signing failed")
      if (userSignature.size != 64 || helperSignature.size != 64) throw WalletException("CRYPTO", "signing failed")
      JSONObject().put("message", Envelope.b64(signed)).put("userSignature", Base58.encodeNoCheck(userSignature))
        .put("helperSignature", Base58.encodeNoCheck(helperSignature)).put("helperKey", helperAddress).toString()
    }
  }

  /** Byte-for-byte twin of server/src/gasless/solana/message.ts (legacy message, fixed account order). */
  private fun gaslessSolanaMessage(
    feePayer: String, user: String, mint: String, decimals: Int, userAta: String, destination: String, recipientOwner: String?,
    feeAta: String, createFeeAccount: Boolean, amount: Long, fee: Long, blockhash: String, cuLimit: Int, cuPrice: Long,
  ): ByteArray {
    val p = SolanaFeePolicy
    val readonly = mutableListOf(mint, p.TOKEN_PROGRAM, p.COMPUTE_BUDGET_PROGRAM)
    if (recipientOwner != null || createFeeAccount) readonly += listOf(p.ATA_PROGRAM, p.SYSTEM_PROGRAM)
    if (recipientOwner != null) readonly += recipientOwner
    if (createFeeAccount) readonly += p.FEE_WALLET
    val keys = listOf(feePayer, user, userAta, destination, feeAta) + readonly
    if (keys.toSet().size != keys.size) throw WalletException("INVALID", "gasless transfer refused: accounts must be distinct")
    fun idx(k: String) = keys.indexOf(k).toByte()
    fun compact(n: Int): ByteArray {
      val out = mutableListOf<Byte>()
      var v = n
      while (true) { val b = v and 0x7f; v = v shr 7; if (v == 0) { out += b.toByte(); return out.toByteArray() }; out += (b or 0x80).toByte() }
    }
    fun le(n: Long, bytes: Int) = ByteArray(bytes) { ((n shr (8 * it)) and 0xff).toByte() }
    fun ix(program: String, accounts: List<String>, data: ByteArray) =
      byteArrayOf(idx(program)) + compact(accounts.size) + accounts.map { idx(it) }.toByteArray() + compact(data.size) + data
    fun transferChecked(dest: String, value: Long) = ix(p.TOKEN_PROGRAM, listOf(userAta, mint, dest, user), byteArrayOf(12) + le(value, 8) + byteArrayOf(decimals.toByte()))
    fun createAta(ata: String, owner: String) = ix(p.ATA_PROGRAM, listOf(feePayer, ata, owner, mint, p.SYSTEM_PROGRAM, p.TOKEN_PROGRAM), byteArrayOf(1))
    val instructions = mutableListOf(ix(p.COMPUTE_BUDGET_PROGRAM, emptyList(), byteArrayOf(2) + le(cuLimit.toLong(), 4)), ix(p.COMPUTE_BUDGET_PROGRAM, emptyList(), byteArrayOf(3) + le(cuPrice, 8)))
    if (recipientOwner != null) instructions += createAta(destination, recipientOwner)
    if (createFeeAccount) instructions += createAta(feeAta, p.FEE_WALLET)
    instructions += transferChecked(destination, amount)
    instructions += transferChecked(feeAta, fee)
    var out = byteArrayOf(2, 1, readonly.size.toByte()) + compact(keys.size)
    for (k in keys) out += (Base58.decodeNoCheck(k)?.takeIf { it.size == 32 } ?: throw WalletException("INVALID", "bad address"))
    out += (Base58.decodeNoCheck(blockhash)?.takeIf { it.size == 32 } ?: throw WalletException("INVALID", "bad blockhash"))
    out += compact(instructions.size)
    for (i in instructions) out += i
    return out
  }

  /** executeBatch([token.transfer(to, amount), token.transfer(feeWallet, fee)]), ABI-encoded by hand. */
  private fun gaslessCallData(token: ByteArray, to: ByteArray, amount: ByteArray, fee: ByteArray, feeWallet: ByteArray): String {
    fun num(n: Int) = ByteArray(32).also { it[31] = (n and 0xff).toByte(); it[30] = ((n shr 8) and 0xff).toByte() }
    fun transfer(a: ByteArray, v: ByteArray) = byteArrayOf(0xa9.toByte(), 0x05, 0x9c.toByte(), 0xbb.toByte()) + a + v
    fun tuple(target: ByteArray, data: ByteArray) = target + num(0) + num(0x60) + num(68) + data + ByteArray(28)
    val body = byteArrayOf(0x34, 0xfc.toByte(), 0xd5.toByte(), 0xbe.toByte()) + num(0x20) + num(2) + num(0x40) + num(0x40 + 224) +
      tuple(token, transfer(to, amount)) + tuple(token, transfer(feeWallet, fee))
    return "0x" + hex(body)
  }

  private fun addressWord(a: String): ByteArray {
    val h = a.lowercase().removePrefix("0x")
    if (h.length != 40 || !h.all { it in '0'..'9' || it in 'a'..'f' }) throw WalletException("INVALID", "gasless transfer refused: address")
    return ByteArray(12) + unhex(h)!!
  }

  private fun word(v: BigInteger): ByteArray {
    val b = v.toByteArray().dropWhile { it == 0.toByte() }.toByteArray()
    return ByteArray(32 - b.size) + b
  }

  private fun minimalBytes(n: Long): ByteArray = word(BigInteger.valueOf(n)).dropWhile { it == 0.toByte() }.toByteArray()

  private fun signOne(input: ByteArray, key: PrivateKey, c: CoinType): String {
    if (c.blockchain() == Blockchain.BITCOIN || c.blockchain() == Blockchain.BITCOINCASH) return signBitcoin(input, key, c)
    val pre = PreSigningOutput.parseFrom(TransactionCompiler.preImageHashes(c, input))
    if (pre.error != SigningError.OK) throw WalletException("INVALID", "cannot sign: ${pre.errorMessage}")
    // Solana, TON and Aptos sign the whole message (pre.data); their pre-image output has a
    // different layout, so the generic dataHash field is not the thing to sign (SPEC §7).
    val wholeMessage = c.blockchain() in setOf(Blockchain.SOLANA, Blockchain.THEOPENNETWORK, Blockchain.APTOS)
    val digest = if (wholeMessage) pre.data.toByteArray() else pre.dataHash.toByteArray()
    val sig = key.sign(digest, c.curve()) ?: throw WalletException("CRYPTO", "signing failed")
    val out = TransactionCompiler.compileWithSignatures(
      c, input, DataVector().apply { add(sig) }, DataVector().apply { add(key.getPublicKey(c).data()) },
    )
    return Envelope.b64(out)
  }

  /**
   * Bitcoin family: every UTXO input needs its own signature, so Trust Wallet
   * Core's Bitcoin signer signs here. Change and the inputs' locking scripts are
   * forced to the wallet's own address so the app layer can't redirect change (SPEC §7).
   */
  private fun signBitcoin(data: ByteArray, key: PrivateKey, c: CoinType): String {
    val parsed = Bitcoin.SigningInput.parseFrom(data)
    if (parsed.coinType != c.value()) throw WalletException("INVALID", "bitcoin input is for another coin")
    val own = c.deriveAddress(key)
    val script = ByteString.copyFrom(BitcoinScript.lockScriptForAddress(own, c).data())
    val b = parsed.toBuilder().setChangeAddress(own).clearPrivateKey().addPrivateKey(ByteString.copyFrom(key.data()))
    for (i in 0 until b.utxoCount) b.setUtxo(i, b.getUtxo(i).toBuilder().setScript(script))
    val out = AnySigner.sign(b.build(), c, Bitcoin.SigningOutput.parser())
    if (out.error != SigningError.OK) throw WalletException("INVALID", "cannot sign: ${out.errorMessage}")
    return Envelope.b64(out.toByteArray())
  }

  /**
   * Open message signing is switched off (9 Nov 2026): signing ANY text or EIP-712 data after one prompt is how
   * drainer sites take tokens without a transaction (Permit, Permit2, NFT listings). Every signature now goes
   * through a function with its own compiled-in rule (signGaslessEvm, signSafe, the dApp ones,
   * signPolymarket). Kept so older JS keeps compiling; it never opens a key (SPEC §7.7).
   */
  @Suppress("UNUSED_PARAMETER")
  fun signMessage(id: String, coinValue: Int, message: String, typed: Boolean, account: Int, activity: FragmentActivity?): String =
    throw WalletException("INVALID", "open message signing is turned off: use a dedicated signing function")

  fun revealSecret(id: String, activity: FragmentActivity?): String = synchronized(lock) {
    withSecret(id, activity, "Show your secret phrase") { it.words ?: it.keyHex!! }
  }

  // MARK: recovery copy (SPEC §3.2)

  fun scanRecovery(): JSONObject = synchronized(lock) {
    val n = recovery.keys("w.").size
    JSONObject().put("found", n > 0).put("walletCount", n)
  }

  fun recoveryHasAddress(address: String): Boolean = synchronized(lock) {
    recovery.keys("i.").any { AddressIndex.contains(recovery.get(it) ?: "", address) }
  }

  fun restore(passcode: String, currentPasscode: String?): JSONArray = synchronized(lock) {
    triesAllowed()
    val cache = Envelope.KeyCache()
    try {
      val opened = recovery.keys("w.").mapNotNull { account ->
        val json = recovery.get(account) ?: return@mapNotNull null
        val env = runCatching { Envelope.parse(json) }.getOrNull() ?: return@mapNotNull null
        runCatching { Triple(account, decodeVault(Envelope.open(json, Envelope.Source.Passcode(passcode), Envelope.Kind.RECOVERY, cache)), env) }.getOrNull()
      }
      if (opened.isEmpty()) {
        if (recovery.keys("w.").isNotEmpty()) recordTry(false)
        throw WalletException("PASSCODE", "wrong passcode, or nothing to recover")
      }
      recordTry(true)

      var lockWith = passcode
      if (main.get("passcode") == null) {
        (opened[0].third.kdf as? Envelope.Kdf.Argon2id)?.let { writePasscode(passcode, Triple(it.salt, it.m, it.t)) }
      } else if (!checkPasscode(passcode)) {
        if (currentPasscode == null || !checkPasscode(currentPasscode)) {
          throw WalletException("PASSCODE", "enter the current passcode to re-lock the recovered wallets")
        }
        lockWith = currentPasscode
      }

      val existing = main.keys("w.").toSet()
      val metaSalt = meta().getString("salt")
      val restored = JSONArray()
      for ((_, records, env) in opened) {
        val salt = (env.kdf as? Envelope.Kdf.Argon2id)?.salt
        val reseal = lockWith != passcode || salt != metaSalt
        for (r in records) if ("w.${r.id}" !in existing) {
          // Bring back the names, networks and backup state the user had.
          val label = readLabel(r.id)
          val rec = if (label == null) r else {
            val names = label.optJSONArray("accounts")
            val byIndex = (0 until (names?.length() ?: 0)).associate { names!!.getJSONObject(it).getInt("index") to names.getJSONObject(it).getString("name") }
            r.copy(name = label.optString("name", r.name), accounts = r.accounts.map { a -> byIndex[a.index]?.let { Account(a.index, it) } ?: a })
          }
          val keep = label?.let { JSONObject().put("name", rec.name).put("coins", it.getJSONArray("coins")).put("backup", it.getJSONObject("backup")) }
          restored.put(info(store(rec, lockWith, cache, reseal, keep)))
        }
      }
      restored
    } finally {
      cache.wipe()
    }
  }

  fun deleteRecovery() = synchronized(lock) { recovery.deleteAll() }

  // MARK: backups (SPEC §3.3)

  fun exportBackup(ids: List<String>, source: Envelope.Source, activity: FragmentActivity?): String = synchronized(lock) {
    if (ids.isEmpty()) throw WalletException("INVALID", "choose at least one wallet")
    // Per-use keys: one unlock prompt per wallet on Android.
    val records = ids.map { id -> withSecret(id, activity, "Back up your wallet") { it } }
    Envelope.seal(Envelope.Kind.BACKUP, encodeVault(records), source)
  }

  fun importBackup(json: String, source: Envelope.Source, passcode: String): JSONArray = synchronized(lock) {
    requirePasscode(passcode)
    val records = decodeVault(Envelope.open(json, source, Envelope.Kind.BACKUP))
    val existing = main.keys("w.").toSet()
    val cache = Envelope.KeyCache()
    try {
      JSONArray(records.filter { "w.${it.id}" !in existing }.map { info(store(it, passcode, cache)) })
    } finally {
      cache.wipe()
    }
  }

  // MARK: backup password (SPEC §3.4)
  // The backup password's Argon2id key, kept on this phone locked with the app passcode, so the
  // backup file can be rebuilt whenever wallets change without asking for the password again.

  fun hasBackupPassword(): Boolean = synchronized(lock) { main.get("backup") != null }

  /** Sets or replaces the backup password. Backups made with an earlier password keep that password. */
  fun setBackupPassword(password: String, passcode: String, activity: FragmentActivity?) = synchronized(lock) {
    if (password.length < MIN_BACKUP_PASSWORD) throw WalletException("INVALID", "the backup password needs at least $MIN_BACKUP_PASSWORD characters")
    requirePasscode(passcode)
    // The backup file opens with this password alone, so whoever sets it can read every wallet. The passcode
    // is typed in the app's own screens; the fingerprint / face prompt (the wallet's hardware key, the same
    // check as sending) is asked here as well, so the passcode by itself is not enough (security audit 15 Nov 2026).
    main.keys("w.").firstOrNull()?.let { withSecret(it.removePrefix("w."), activity, "Set your backup password") { } }
    val salt = Envelope.random(16)
    val key = Envelope.argon2id(password, salt, Envelope.DEFAULT_M, Envelope.DEFAULT_T)
    try {
      val m = meta()
      val sealed = Envelope.seal(Envelope.Kind.RECOVERY, key, Envelope.Source.Passcode(passcode),
        Envelope.unb64(m.getString("salt")), m.getInt("m"), m.getInt("t"))
      main.set("backup", JSONObject().put("v", 1).put("salt", Envelope.b64(salt)).put("m", Envelope.DEFAULT_M)
        .put("t", Envelope.DEFAULT_T).put("key", sealed).toString())
    } finally {
      key.fill(0)
    }
  }

  /**
   * A backup envelope with every wallet on this phone, locked with the backup password. Needs only
   * the app passcode (secrets come from the passcode-locked recovery copy, no fingerprint prompt).
   */
  fun buildBackup(passcode: String): String = synchronized(lock) {
    val b = JSONObject(main.get("backup") ?: throw WalletException("INVALID", "set a backup password first"))
    val cache = Envelope.KeyCache()
    var key: ByteArray? = null
    triesAllowed()
    try {
      key = try {
        Envelope.open(b.getString("key"), Envelope.Source.Passcode(passcode), Envelope.Kind.RECOVERY, cache)
      } catch (e: WalletException) {
        recordTry(false)
        throw WalletException("PASSCODE", "wrong passcode")
      }
      val records = main.keys("w.").sorted().map { account ->
        val entry = recovery.get(account) ?: throw WalletException("NOT_FOUND", "no recovery entry for $account")
        val r = decodeVault(Envelope.open(entry, Envelope.Source.Passcode(passcode), Envelope.Kind.RECOVERY, cache)).firstOrNull()
          ?: throw WalletException("CRYPTO", "empty recovery entry")
        val info = info(load(account.removePrefix("w.")))
        withCurrentNames(r, info).copy(name = info.getString("name"))
      }
      if (records.isEmpty()) throw WalletException("INVALID", "there are no wallets to back up")
      Envelope.seal(Envelope.Kind.BACKUP, encodeVault(records), Envelope.Source.Derived(key),
        Envelope.unb64(b.getString("salt")), b.getInt("m"), b.getInt("t"))
    } finally {
      key?.fill(0)
      cache.wipe()
    }
  }

  // MARK: logout

  fun wipe(keepRecovery: Boolean) = synchronized(lock) {
    main.deleteAll()
    KeyVault.delete()
    if (!keepRecovery) recovery.deleteAll()
  }

  // MARK: helpers that never touch stored secrets

  fun previewAddresses(words: String, passphrase: String?, coins: List<Int>, account: Int, solanaPath: String): JSONArray =
    previewAccounts(words, passphrase, coins, account, 1, solanaPath).getJSONObject(0).getJSONArray("addresses")

  /** Addresses of [count] accounts from [from], for finding used accounts before an import. */
  fun previewAccounts(words: String, passphrase: String?, coins: List<Int>, from: Int, count: Int, solanaPath: String): JSONArray {
    if (solanaPath !in SOLANA_PATHS) throw WalletException("INVALID", "solanaPath must be phantom or trust")
    if (from < 0 || count !in 1..100 || from.toLong() + count > 0x80000000L) throw WalletException("INVALID", "bad account range")
    val normalized = normalise(words)
    if (!Mnemonic.isValid(normalized)) throw WalletException("INVALID", "this secret phrase is not valid")
    val hd = HDWallet(normalized, passphrase ?: "")
    val list = if (coins.isEmpty()) CoinType.values().toList() else coins.map(::coin)
    return JSONArray((from until from + count).map { account ->
      JSONObject().put("account", account).put("addresses", JSONArray(list.map {
        JSONObject().put("coin", it.value()).put("address", address(hd, it, account, solanaPath)).put("derivationPath", accountPath(it, account, solanaPath))
      }))
    })
  }

  fun envelopeDigest(json: String, source: Envelope.Source): String =
    hex(MessageDigest.getInstance("SHA-256").digest(Envelope.open(json, source)))

  fun validateAddress(address: String, coinValue: Int): Boolean =
    CoinType.createFromValue(coinValue)?.let { AnyAddress.isValid(address, it) } ?: false
}

/** Address index (SPEC §5). */
object AddressIndex {
  fun normalise(address: String): String {
    val a = address.trim()
    return if (a.lowercase().startsWith("0x") || a == a.lowercase() || a == a.uppercase()) a.lowercase() else a
  }

  private fun hash(salt: ByteArray, address: String): String =
    WalletStore.hex(MessageDigest.getInstance("SHA-256").digest(salt + normalise(address).toByteArray(Charsets.UTF_8)))

  fun build(addresses: List<String>): String {
    val salt = Envelope.random(16)
    val hashes = addresses.map { hash(salt, it) }.toSortedSet()
    return JSONObject().put("v", 1).put("salt", Envelope.b64(salt)).put("hashes", JSONArray(hashes.toList())).toString()
  }

  fun contains(indexJson: String, address: String): Boolean {
    if (address.isBlank()) return false
    val o = runCatching { JSONObject(indexJson) }.getOrNull() ?: return false
    if (o.optInt("v") != 1) return false
    val salt = runCatching { Envelope.unb64(o.getString("salt")) }.getOrNull() ?: return false
    val hashes = o.optJSONArray("hashes") ?: return false
    val h = hash(salt, address)
    return (0 until hashes.length()).any { hashes.getString(it) == h }
  }
}
