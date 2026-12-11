package app.foxsafe.walletcore

import androidx.fragment.app.FragmentActivity
import expo.modules.kotlin.exception.CodedException
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition
import expo.modules.kotlin.records.Field
import expo.modules.kotlin.records.Record
import org.json.JSONArray
import org.json.JSONObject
import wallet.core.jni.Mnemonic

class CreateWalletOptions : Record {
  @Field val name: String = ""
  @Field val kind: String = "multi"
  @Field val coin: Int? = null
  @Field val wordCount: Int = 12
  @Field val coins: List<Int>? = null
  @Field val passcode: String = ""
}

class ImportMnemonicOptions : Record {
  @Field val name: String = ""
  @Field val words: String = ""
  @Field val passphrase: String? = null
  @Field val kind: String = "multi"
  @Field val coin: Int? = null
  @Field val coins: List<Int>? = null
  @Field val solanaPath: String = "phantom"
  @Field val accounts: Int = 1
  @Field val passcode: String = ""
}

class ImportPrivateKeyOptions : Record {
  @Field val name: String = ""
  @Field val privateKey: String = ""
  @Field val coin: Int = 0
  @Field val passcode: String = ""
}

/** { type: 'password', password } or { type: 'prf', prf: base64 } */
class LockOptions : Record {
  @Field val type: String = ""
  @Field val password: String? = null
  @Field val prf: String? = null

  fun source(): Envelope.Source = when (type) {
    "password" -> {
      val p = password
      if (p == null || p.length < 8) throw WalletException("PASSCODE", "backup password needs at least 8 characters")
      Envelope.Source.Passcode(p)
    }
    "prf" -> Envelope.Source.Prf(Envelope.unb64(prf ?: throw WalletException("INVALID", "bad passkey output")))
    else -> throw WalletException("INVALID", "lock type must be password or prf")
  }
}

/** Test-vector helper input: { passcode } | { prfHex } | { keyHex } */
class VectorSecret : Record {
  @Field val passcode: String? = null
  @Field val prfHex: String? = null
  @Field val keyHex: String? = null

  fun source(): Envelope.Source = when {
    passcode != null -> Envelope.Source.Passcode(passcode)
    prfHex != null -> Envelope.Source.Prf(WalletStore.unhex(prfHex) ?: throw WalletException("INVALID", "bad hex"))
    keyHex != null -> Envelope.Source.Key(WalletStore.unhex(keyHex) ?: throw WalletException("INVALID", "bad hex"))
    else -> throw WalletException("INVALID", "no secret given")
  }
}

private fun toJs(v: Any?): Any? = when (v) {
  is JSONObject -> v.keys().asSequence().associateWith { toJs(v.get(it)) }
  is JSONArray -> (0 until v.length()).map { toJs(v.get(it)) }
  JSONObject.NULL, Unit -> null
  else -> v
}

/** Runs a store call and turns its errors into JavaScript errors with the same code prefixes as iOS. */
private inline fun <T> call(body: () -> T): Any? = try {
  toJs(body())
} catch (e: WalletException) {
  throw CodedException(e.code, e.message, e)
}

class FoxsafeWalletCoreModule : Module() {
  private val store by lazy {
    WalletStore(appContext.reactContext?.applicationContext ?: throw CodedException("CRYPTO", "no Android context", null))
  }
  private val activity get() = appContext.currentActivity as? FragmentActivity

  override fun definition() = ModuleDefinition {
    Name("FoxsafeWalletCore")

    OnCreate { System.loadLibrary("TrustWalletCore") }

    // Plain checks (no secrets)
    Function("isHardwareBacked") { KeyVault.isHardwareBacked }
    Function("validateMnemonic") { words: String ->
      Mnemonic.isValid(words.lowercase().trim().split(Regex("\\s+")).joinToString(" "))
    }
    Function("validateAddress") { address: String, coin: Int -> store.validateAddress(address, coin) }

    // Passcode
    AsyncFunction("hasPasscode") { call { store.hasPasscode() } }
    AsyncFunction("setPasscode") { p: String -> call { store.setPasscode(p) } }
    AsyncFunction("verifyPasscode") { p: String -> call { store.verifyPasscode(p) } }
    AsyncFunction("changePasscode") { old: String, new: String -> call { store.changePasscode(old, new) } }

    // Wallets
    AsyncFunction("createWallet") { o: CreateWalletOptions ->
      call { store.createWallet(o.name, o.kind, o.coin, o.wordCount, o.coins, o.passcode) }
    }
    AsyncFunction("importMnemonic") { o: ImportMnemonicOptions ->
      call { store.importMnemonic(o.name, o.words, o.passphrase, o.kind, o.coin, o.coins, o.solanaPath, o.accounts, o.passcode) }
    }
    AsyncFunction("importPrivateKey") { o: ImportPrivateKeyOptions ->
      call { store.importPrivateKey(o.name, o.privateKey, o.coin, o.passcode) }
    }
    AsyncFunction("listWallets") { call { store.list() } }
    AsyncFunction("renameWallet") { id: String, name: String -> call { store.update(id) { it.put("name", name) } } }
    AsyncFunction("setCoins") { id: String, coins: List<Int> -> call { store.setCoins(id, coins, activity) } }
    AsyncFunction("setSolanaPath") { id: String, solanaPath: String, passcode: String ->
      call { store.setSolanaPath(id, solanaPath, passcode, activity) }
    }
    AsyncFunction("deleteWallet") { id: String, passcode: String -> call { store.delete(id, passcode) } }
    AsyncFunction("deleteWalletWithBiometrics") { id: String, reason: String -> call { store.deleteWithBiometrics(id, reason, activity) } }
    AsyncFunction("getAddresses") { id: String, coins: List<Int>, account: Int? -> call { store.addresses(id, coins, account ?: 0) } }
    AsyncFunction("addAccount") { id: String, name: String?, passcode: String -> call { store.addAccount(id, name, passcode, activity) } }
    AsyncFunction("removeAccount") { id: String, index: Int, passcode: String -> call { store.removeAccount(id, index, passcode, activity) } }
    AsyncFunction("renameAccount") { id: String, index: Int, name: String -> call { store.renameAccount(id, index, name) } }
    AsyncFunction("markBackedUp") { id: String, method: String ->
      call {
        store.update(id) { info ->
          val b = info.getJSONObject("backup")
          when (method) {
            "manual" -> b.put("manual", true)
            "cloud" -> b.put("cloud", true)
            else -> throw WalletException("INVALID", "method must be manual or cloud")
          }
        }
      }
    }

    // Signing and showing the phrase (fingerprint / face / PIN on a real device)
    AsyncFunction("signTransaction") { id: String, coin: Int, input: String, account: Int?, hint: String? ->
      call { store.signTransaction(id, coin, input, account ?: 0, activity, hint) }
    }
    // Marker: every send is shown on the secure send screen before the prompt (SPEC §7.13). `hint` = {lang?, to?}.
    Function("confirmsSends") { true }
    // Development builds only: lets the self-test sign without the screen. Does nothing in release builds.
    Function("skipSendScreenForTests") { skip: Boolean -> if (BuildConfig.DEBUG) SecureSendScreen.skipForTests = skip }
    // Marker: this build's signTransactions also allows up to two energy payments (≤ 0.5 TRX each).
    Function("signsTronEnergyPayments") { true }
    AsyncFunction("signTransactions") { id: String, coin: Int, inputs: List<String>, account: Int?, hint: String? ->
      call { store.signTransactions(id, coin, inputs, account ?: 0, activity, hint) }
    }
    // Vault payouts, one prompt (SPEC §7.10). `vaultAddress` is empty when this build has no Vault.
    Function("vaultAddress") { WalletStore.VaultPolicy.VAULT }
    AsyncFunction("signVaultRound") { id: String, coin: Int, inputs: List<String>, account: Int? ->
      call { store.signVaultRound(id, coin, inputs, account ?: 0, activity) }
    }
    AsyncFunction("signCosmos") { id: String, coin: Int, input: String, account: Int? ->
      call { store.signCosmos(id, coin, input, account ?: 0, activity) }
    }
    AsyncFunction("signNetwork") { id: String, coin: Int, input: String, account: Int? ->
      call { store.signNetwork(id, coin, input, account ?: 0, activity) }
    }
    // The tokens this build takes an EVM network fee in (chain id → contracts). Compiled, read-only.
    Function("gaslessEvmFeeTokens") { WalletStore.EvmFeePolicy.feeTokens }
    AsyncFunction("signGaslessEvm") { id: String, coin: Int, typedData: String, request: String, account: Int? ->
      call { store.signGaslessEvm(id, coin, typedData, request, account ?: 0, activity) }
    }
    AsyncFunction("signGaslessSolana") { id: String, message: String, request: String, account: Int? ->
      call { store.signGaslessSolana(id, message, request, account ?: 0, activity) }
    }

    // PAX Gold on Solana: one fully checked swap, one unlock (GoldSwap.kt).
    AsyncFunction("signGoldSwapSolana") { id: String, message: String, request: String, account: Int? ->
      call { store.signGoldSwapSolana(id, message, request, account ?: 0, activity) }
    }
    // The rule's verdict on a message, with no screen, no unlock and no key (the app's pre-check; the self-test).
    Function("goldSwapCheck") { message: String, request: String -> store.goldSwapCheck(message, request) }
    // The compiled gold rule, for the app's gate: which table, which limits, which price.
    Function("goldSwapRule") {
      mapOf(
        "version" to 1, "table" to GoldSwap.FOX_TABLE, "tableHash" to GoldSwap.ENTRIES_HASH, "tableHashNow" to GoldSwap.entriesHashNow(),
        "builtPrice" to GoldSwap.BUILT_PRICE.toInt(), "hardCeiling" to GoldSwap.HARD_CEILING.toInt(), "buyMax" to GoldSwap.LABS_BUY_MAX.toString(), "saleMax" to GoldSwap.SALE_MAX.toString(),
        "slippageMax" to GoldSwap.SLIPPAGE_MAX.toInt(), "placeholderKey" to GoldSwap.PLACEHOLDER_KEY, "placeholderAccount" to GoldSwap.PLACEHOLDER_ACCOUNT,
        // This phone's own derivation of two token accounts of Foxsafe's fee wallet (classic Token, Token-2022), for the self-test.
        "derivedClassic" to (store.goldSwapAccount(GoldSwap.FEE_WALLET, GoldSwap.USDC) ?: ""), "derivedToken2022" to (store.goldSwapAccount(GoldSwap.FEE_WALLET, GoldSwap.PAXG) ?: ""),
      )
    }
    AsyncFunction("signDappMessage") { id: String, coin: Int, messageHex: String, request: String, account: Int? ->
      call { store.signDappMessage(id, coin, messageHex, request, account ?: 0, activity) }
    }
    AsyncFunction("signDappTypedData") { id: String, coin: Int, typedData: String, request: String, account: Int? ->
      call { store.signDappTypedData(id, coin, typedData, request, account ?: 0, activity) }
    }
    AsyncFunction("signDappEvm") { id: String, coin: Int, input: String, request: String, account: Int? ->
      call { store.signDappEvm(id, coin, input, request, account ?: 0, activity) }
    }
    AsyncFunction("signDappSolana") { id: String, kind: String, payload: String, request: String, account: Int? ->
      call { store.signDappSolana(id, kind, payload, request, account ?: 0, activity) }
    }
    AsyncFunction("signDappTron") { id: String, rawDataHex: String, request: String, account: Int? ->
      call { store.signDappTron(id, rawDataHex, request, account ?: 0, activity) }
    }
    // AI agent connect proof (SPEC §7.14, build 23): the native code builds the text; the app passes only the pairing id.
    AsyncFunction("signAgentProof") { id: String, coin: Int, pairingId: String, account: Int? ->
      call { store.signAgentProof(id, coin, pairingId, account ?: 0, activity) }
    }
    AsyncFunction("signTronMultisig") { id: String, rawDataHex: String, request: String, account: Int? ->
      call { store.signTronMultisig(id, rawDataHex, request, account ?: 0, activity) }
    }
    AsyncFunction("signSafe") { id: String, coin: Int, typedData: String, request: String, account: Int? ->
      call { store.signSafe(id, coin, typedData, request, account ?: 0, activity) }
    }
    // Polymarket (SPEC §7.11). `polymarketBuilderCode` is empty until Foxsafe's builder code is compiled in.
    Function("polymarketBuilderCode") { WalletStore.PolymarketPolicy.BUILDER_CODE }
    AsyncFunction("signPolymarket") { id: String, coin: Int, typedData: String, request: String, account: Int? ->
      call { store.signPolymarket(id, coin, typedData, request, account ?: 0, activity) }
    }
    AsyncFunction("signMessage") { id: String, coin: Int, message: String, account: Int? ->
      call { store.signMessage(id, coin, message, false, account ?: 0, activity) }
    }
    AsyncFunction("signTypedData") { id: String, coin: Int, json: String, account: Int? ->
      call { store.signMessage(id, coin, json, true, account ?: 0, activity) }
    }
    AsyncFunction("revealSecret") { id: String -> call { store.revealSecret(id, activity) } }

    // On-phone recovery
    AsyncFunction("scanRecovery") { call { store.scanRecovery() } }
    AsyncFunction("recoveryHasAddress") { address: String -> call { store.recoveryHasAddress(address) } }
    AsyncFunction("restoreFromRecovery") { passcode: String, currentPasscode: String? -> call { store.restore(passcode, currentPasscode) } }
    AsyncFunction("deleteRecovery") { call { store.deleteRecovery() } }

    // Backups
    AsyncFunction("exportBackup") { ids: List<String>, lock: LockOptions -> call { store.exportBackup(ids, lock.source(), activity) } }
    AsyncFunction("importBackup") { envelope: String, lock: LockOptions, passcode: String ->
      call { store.importBackup(envelope, lock.source(), passcode) }
    }

    // Logout
    // Backup password: the backup file is rebuilt with it whenever wallets change (SPEC §3.4)
    AsyncFunction("hasBackupPassword") { call { store.hasBackupPassword() } }
    AsyncFunction("setBackupPassword") { password: String, passcode: String -> call { store.setBackupPassword(password, passcode, activity) } }
    AsyncFunction("buildBackup") { passcode: String -> call { store.buildBackup(passcode) } }
    /** Android only: saves the encrypted backup in Downloads/Foxsafe (kept after uninstalling). */
    AsyncFunction("saveBackupFile") { name: String, content: String ->
      call {
        val context = appContext.reactContext?.applicationContext ?: throw WalletException("CRYPTO", "no Android context")
        BackupFile.save(context, name, content)
      }
    }

    // Opening the app with a fingerprint (never used for wallet keys)
    Function("unlockStatus") { AppUnlock.status(appContext.reactContext?.applicationContext ?: throw CodedException("CRYPTO", "no Android context", null)) }
    AsyncFunction("enableUnlock") { passcode: String, reason: String ->
      call {
        if (!store.verifyPasscode(passcode)) throw WalletException("PASSCODE", "wrong passcode")
        val context = appContext.reactContext?.applicationContext ?: throw WalletException("CRYPTO", "no Android context")
        AppUnlock.enable(context, activity, reason)
      }
    }
    AsyncFunction("unlockWithBiometrics") { reason: String -> call { AppUnlock.unlock(activity, reason) } }
    AsyncFunction("disableUnlock") { AppUnlock.disable() }

    AsyncFunction("wipe") { keepRecovery: Boolean ->
      call {
        AppUnlock.disable()
        store.wipe(keepRecovery)
      }
    }

    // Helpers that never read stored secrets
    AsyncFunction("previewAddresses") { words: String, passphrase: String?, coins: List<Int>, account: Int?, solanaPath: String? ->
      call { store.previewAddresses(words, passphrase, coins, account ?: 0, solanaPath ?: "phantom") }
    }
    AsyncFunction("previewAccounts") { words: String, passphrase: String?, coins: List<Int>, from: Int, count: Int, solanaPath: String ->
      call { store.previewAccounts(words, passphrase, coins, from, count, solanaPath) }
    }
    AsyncFunction("envelopeDigest") { json: String, secret: VectorSecret -> call { store.envelopeDigest(json, secret.source()) } }
  }
}
