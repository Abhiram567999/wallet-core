// JavaScript face of the native module (ios/, android/). Secrets stay in
// native code: these calls return wallet descriptions and addresses, never a
// phrase or key, except `revealSecret`, which asks for Face ID / the device
// passcode first and exists so the owner can write their phrase down.
//
// Errors are thrown with a code prefix: PASSCODE, INVALID, NOT_FOUND,
// ENVELOPE_AUTH (wrong passcode/password or a changed file), CRYPTO, KEYCHAIN.

import { requireOptionalNativeModule } from 'expo-modules-core';
import type { AddressInfo, CoinType, SolanaPath, WalletInfo } from './types.ts';

export interface CreateWalletOptions {
  name: string;
  kind: 'single' | 'multi' | 'hd';
  /** Required when kind is 'single'. */
  coin?: CoinType;
  /** 12 (default) or 24 words. */
  wordCount?: 12 | 24;
  /** Chains shown on the home screen (multi only). Addresses for every chain are derived anyway. */
  coins?: CoinType[];
  /** App passcode: checked, and used to lock the on-phone recovery copy. */
  passcode: string;
}

export interface ImportMnemonicOptions {
  name: string;
  words: string;
  passphrase?: string;
  kind: 'single' | 'multi' | 'hd';
  coin?: CoinType;
  coins?: CoinType[];
  /** How Solana addresses are derived (docs/SPEC.md §2.2). Default 'phantom'. */
  solanaPath?: SolanaPath;
  /** hd only: bring back accounts 0 … n-1 at once (default 1, at most 500). */
  accounts?: number;
  passcode: string;
}

export interface ImportPrivateKeyOptions {
  name: string;
  /** Hex, with or without 0x. Solana also: base58 (Phantom / Solflare export) or the CLI's JSON array. */
  privateKey: string;
  coin: CoinType;
  passcode: string;
}

export type BackupLock = { type: 'password'; password: string } | { type: 'prf'; prf: string /* base64 */ };

export interface RecoveryScan {
  /** True when an on-phone recovery copy was found. */
  found: boolean;
  walletCount: number;
}

export interface NativeWalletCore {
  /** False in the simulator (no Secure Enclave). */
  isHardwareBacked(): boolean;
  validateMnemonic(words: string): boolean;
  validateAddress(address: string, coin: CoinType): boolean;

  // App passcode (also locks the on-phone recovery copy)
  hasPasscode(): Promise<boolean>;
  setPasscode(passcode: string): Promise<void>;
  verifyPasscode(passcode: string): Promise<boolean>;
  changePasscode(oldPasscode: string, newPasscode: string): Promise<void>;

  // Wallets
  createWallet(options: CreateWalletOptions): Promise<WalletInfo>;
  importMnemonic(options: ImportMnemonicOptions): Promise<WalletInfo>;
  importPrivateKey(options: ImportPrivateKeyOptions): Promise<WalletInfo>;
  listWallets(): Promise<WalletInfo[]>;
  renameWallet(id: string, name: string): Promise<WalletInfo>;
  /** Chains shown. HD accounts derive addresses for a newly switched-on chain then, which asks for Face ID. */
  setCoins(id: string, coins: CoinType[]): Promise<WalletInfo>;
  /** Changes how Solana addresses are derived; the Solana address of every account changes. */
  setSolanaPath(id: string, solanaPath: SolanaPath, passcode: string): Promise<WalletInfo>;
  deleteWallet(id: string, passcode: string): Promise<void>;
  /** Removes a wallet after Face ID / fingerprint (the wallet's own key is opened to prove it's the owner). */
  deleteWalletWithBiometrics?(id: string, reason: string): Promise<void>;
  /** `account` is the HD account index (default 0). */
  getAddresses(id: string, coins: CoinType[], account?: number): Promise<AddressInfo[]>;
  /** Adds the next HD account on a phrase wallet (Face ID + passcode). */
  addAccount(id: string, name: string | null, passcode: string): Promise<WalletInfo>;
  removeAccount(id: string, index: number, passcode: string): Promise<WalletInfo>;
  renameAccount(id: string, index: number, name: string): Promise<WalletInfo>;
  markBackedUp(id: string, method: 'manual' | 'cloud'): Promise<WalletInfo>;

  // Signing. `input` is a Trust Wallet Core SigningInput protobuf (base64)
  // built WITHOUT a private key; returns the SigningOutput protobuf (base64).
  signTransaction(id: string, coin: CoinType, input: string, account?: number, hint?: string): Promise<string>;
  /**
   * A transaction plus Foxsafe's network-fee extras with ONE Face ID: at most one fee transfer
   * (TRON USDT, ≤ 5 USDT, to the fee wallet built into the native code) and, from builds with
   * `signsTronEnergyPayments`, at most two energy payments (plain TRX, ≤ 0.5 TRX each), all from
   * this wallet. Anything else is refused natively. Builds from 2026-10-23 on; use `signTransactions` below.
   */
  signTransactions?(id: string, coin: CoinType, inputs: string[], account?: number, hint?: string): Promise<string[]>;
  /** Build 22 on: every send is shown on the secure send screen before Face ID (SPEC §7.13). */
  confirmsSends?(): boolean;
  /** Development builds only (the self-test). */
  skipSendScreenForTests?(skip: boolean): void;
  /** Present (returns true) in builds whose signTransactions allows TRON energy payments (SPEC §7.2). */
  signsTronEnergyPayments?(): boolean;
  /** The Vault's TRON address compiled into this build ('' = none). Build 19 on (SPEC §7.10). */
  vaultAddress?(): string;
  /** Vault payout round with ONE Face ID: 1–8 TRON transactions from the Vault, plain TRX (≤ 3,000 TRX in all) or USDT to the hardware wallet (SPEC §7.10). */
  signVaultRound?(id: string, coin: CoinType, inputs: string[], account?: number): Promise<string[]>;
  /**
   * Gasless EVM send with ONE Face ID: signs the EntryPoint 0.8 operation (EIP-712 JSON) and, when
   * `request.upgradeNonce` ≥ 0, the EIP-7702 upgrade to the built-in Simple7702Account. Native code
   * refuses unless the operation is exactly [transfer(to, amount), transfer(Foxsafe, fee ≤ the token's cap)] of an
   * allowed token from this wallet, paid by a paymaster (stablecoins: 5; Tether Gold on Ethereum: 0.0015 XAUT). Returns JSON {signature, authorization?}.
   * Builds from 2026-10-24 on.
   */
  signGaslessEvm?(id: string, coin: CoinType, typedData: string, request: string, account?: number): Promise<string>;
  /** The tokens this build takes an EVM network fee in: chain id → contracts (lowercase). Compiled into native code. Builds with Tether Gold as a fee token on. */
  gaslessEvmFeeTokens?(): Record<string, string[]>;
  /** Safe owner signature for one EIP-712 SafeTx, with Foxsafe's compiled-in Safe rule (SPEC §7.7). */
  signSafe?(id: string, coin: CoinType, typedData: string, request: string, account?: number): Promise<string>;
  /** Foxsafe's Polymarket builder code compiled into this build ('' = none yet). Polymarket builds on (SPEC §7.11). */
  polymarketBuilderCode?(): string;
  /** One Polymarket EIP-712 signature (login, Deposit Wallet order or batch) with the compiled-in rule (SPEC §7.11). */
  signPolymarket?(id: string, coin: CoinType, typedData: string, request: string, account?: number): Promise<string>;
  /** dApp signatures with Foxsafe's compiled-in dApp rule (SPEC §7.9). Build 16 on. */
  signDappMessage?(id: string, coin: CoinType, messageHex: string, request: string, account?: number): Promise<string>;
  signDappTypedData?(id: string, coin: CoinType, typedData: string, request: string, account?: number): Promise<string>;
  signDappEvm?(id: string, coin: CoinType, input: string, request: string, account?: number): Promise<string>;
  signDappSolana?(id: string, kind: 'message' | 'transaction', payload: string, request: string, account?: number): Promise<string>;
  signDappTron?(id: string, rawDataHex: string, request: string, account?: number): Promise<string>;
  /** AI agent connect proof: the native code builds and signs the text (SPEC §7.14). Returns JSON {address, signature}. Build 23 on. */
  signAgentProof?(id: string, coin: CoinType, pairingId: string, account?: number): Promise<string>;
  /** TRON multisig: one Foxsafe-made permission setup or multisig send, with its compiled-in rule (SPEC §7.8). */
  signTronMultisig?(id: string, rawDataHex: string, request: string, account?: number): Promise<string>;
  /**
   * Gasless Solana send with ONE Face ID: native code rebuilds the message from `request` and signs
   * only if it matches `message` (base64) byte for byte. Returns the base58 signature.
   * Builds from 2026-10-24 on.
   */
  signGaslessSolana?(id: string, message: string, request: string, account?: number): Promise<string>;
  /**
   * PAX Gold on Solana: ONE swap between USDC or USDT and PAX Gold, with ONE Face ID. Native code checks every byte
   * of `message` (base64, v0, with the two placeholders) against its compiled rule, shows its own screen, then writes
   * a one-time helper key over the placeholders and signs. Returns JSON {message, userSignature, helperSignature, helperKey}.
   */
  signGoldSwapSolana?(id: string, message: string, request: string, account?: number): Promise<string>;
  /** The same rule's verdict on a message, with no screen, no Face ID and no key. Returns JSON {ok, why?, …}. */
  goldSwapCheck?(message: string, request: string): string;
  /** The compiled gold rule: table address and hash, limits, the price when the app was built. */
  goldSwapRule?(): GoldSwapRule;
  /**
   * Cosmos-family send or THORChain deposit (Protobuf mode, built by cosmosSendInput /
   * thorchainDepositInput without any key). Native code checks every message is from this
   * wallet, adds its public key and signs. Returns the Cosmos SigningOutput (base64).
   * Builds from 2026-11 (build 11) on.
   */
  signCosmos?(id: string, coin: CoinType, input: string, account?: number): Promise<string>;
  /**
   * XRP, Stellar, Polkadot, NEAR, TON, Aptos, Sui, Cardano: one plain transfer, checked
   * and completed (public key, sender, Cardano change) natively. Build 12 on.
   */
  signNetwork?(id: string, coin: CoinType, input: string, account?: number): Promise<string>;
  /** Switched off in native code since 9 Nov 2026 (always refuses); use a dedicated signing function. */
  signMessage(id: string, coin: CoinType, message: string, account?: number): Promise<string>;
  /** Switched off in native code since 9 Nov 2026 (always refuses); use a dedicated signing function. */
  signTypedData(id: string, coin: CoinType, json: string, account?: number): Promise<string>;
  revealSecret(id: string): Promise<string>;

  // On-phone recovery (survives uninstalling the app)
  scanRecovery(): Promise<RecoveryScan>;
  recoveryHasAddress(address: string): Promise<boolean>;
  /** `currentPasscode` is needed only if a different passcode was set after reinstalling. */
  restoreFromRecovery(passcode: string, currentPasscode?: string | null): Promise<WalletInfo[]>;
  deleteRecovery(): Promise<void>;

  // Backups to the user's own cloud: an envelope JSON string
  exportBackup(ids: string[], lock: BackupLock): Promise<string>;
  importBackup(envelope: string, lock: BackupLock, passcode: string): Promise<WalletInfo[]>;

  // Backup password (builds from 2026-10-25 on). The password's key is kept on the phone locked
  // with the app passcode, so the backup can be rebuilt whenever wallets change.
  hasBackupPassword?(): Promise<boolean>;
  /** Sets or replaces it (at least 8 characters). Files made with an earlier password keep that password. */
  setBackupPassword?(password: string, passcode: string): Promise<void>;
  /** Envelope JSON with every wallet on the phone, locked with the backup password. Only the passcode is asked. */
  buildBackup?(passcode: string): Promise<string>;
  /** Android only: writes the file to Downloads/Foxsafe (kept after uninstalling); returns where. */
  saveBackupFile?(name: string, content: string): Promise<string>;

  // iCloud backup (iOS builds from 2026-10-27 on)
  /** Signed in to iCloud with iCloud Drive on. */
  cloudAvailable?(): boolean;
  /** Saves `content` as Backups/<name> in the app's hidden iCloud Drive folder; returns the save time (ms). */
  cloudWrite?(container: string, name: string, content: string): Promise<number>;
  /** Finds and downloads Backups/<name> (also on a new iPhone). */
  cloudRead?(container: string, name: string, timeoutSeconds: number): Promise<{ found: boolean; content?: string; modified?: number }>;

  // Opening the app with Face ID / Touch ID / fingerprint (its own key; never used for wallet keys).
  // Turned off by the phone when a face or finger is added, so the passcode is needed again.
  unlockStatus?(): BiometricUnlockStatus;
  /** Checks the passcode, creates the key and asks for Face ID once. Anything but 'ok' leaves it off. */
  enableUnlock?(passcode: string, reason: string): Promise<BiometricUnlockResult>;
  unlockWithBiometrics?(reason: string): Promise<BiometricUnlockResult>;
  disableUnlock?(): Promise<void>;

  /** Logout: removes wallets from the phone. keepRecovery leaves the passcode-locked recovery copy. */
  wipe(keepRecovery: boolean): Promise<void>;

  // Helpers that never read stored secrets (import preview, test vectors)
  /** solanaPath defaults to 'phantom'; pass 'trust' for Trust Wallet Core's default Solana path. */
  previewAddresses(words: string, passphrase: string | null, coins: CoinType[], account?: number, solanaPath?: SolanaPath): Promise<AddressInfo[]>;
  /** Addresses of `count` (1-100) accounts from `from`, to find used accounts before an import. */
  previewAccounts(words: string, passphrase: string | null, coins: CoinType[], from: number, count: number, solanaPath: SolanaPath): Promise<{ account: number; addresses: AddressInfo[] }[]>;
  envelopeDigest(json: string, secret: { passcode?: string; prfHex?: string; keyHex?: string }): Promise<string>;
}

const native = requireOptionalNativeModule<NativeWalletCore>('FoxsafeWalletCore');

/**
 * False when the app runs without its native code, e.g. in Expo Go for a
 * design preview. Wallet features then fail with an UNAVAILABLE error instead
 * of crashing the app at start-up.
 */
export const isWalletCoreAvailable = native != null;

export const WalletCore: NativeWalletCore =
  native ??
  new Proxy({} as NativeWalletCore, {
    get: (_, name) => () => {
      throw new Error(`UNAVAILABLE: wallet core not in this build (${String(name)}); use the Foxsafe development build`);
    },
  });

/**
 * Signs a payment and its fee transfer with one Face ID. Builds without the
 * batch function ask once per transaction.
 */
/** The Vault address compiled into this build, or '' (older builds and builds without a Vault). */
export const vaultAddress = (): string => (typeof native?.vaultAddress === 'function' ? native.vaultAddress() : '');
export const canSignVaultRound = () => typeof native?.signVaultRound === 'function';
/** Signs a Vault payout round with one Face ID; refused natively unless every transaction fits SPEC §7.10. */
export function signVaultRound(id: string, coin: CoinType, inputs: string[], account?: number): Promise<string[]> {
  if (!native?.signVaultRound) return Promise.reject(new Error('this build cannot sign Vault payouts'));
  return native.signVaultRound(id, coin, inputs, account);
}

/**
 * What the secure send screen may use from the app (SPEC §7.13): the app's language, and for a Solana
 * token send the receiver's own address (the native code checks it leads to the signed token account).
 */
export interface SendHint {
  lang?: string;
  to?: string;
  /** The button colour id (Settings › Appearance) for the marked address letters; the native code holds the colours. */
  color?: string;
}

/** This build shows every send on the native secure screen (the tick and the slide live there). */
export const canConfirmSends = () => native?.confirmsSends?.() === true;

export async function signTransactions(id: string, coin: CoinType, inputs: string[], account?: number, hint?: SendHint): Promise<string[]> {
  if (typeof native?.signTransactions === 'function') return native.signTransactions(id, coin, inputs, account, hint ? JSON.stringify(hint) : undefined);
  const out: string[] = [];
  for (const input of inputs) out.push(await WalletCore.signTransaction(id, coin, input, account));
  return out;
}

export interface GaslessEvmRequest {
  /** Build 22 on: JSON {lang} for the secure send screen (SPEC §7.13). */
  hint?: string;
  token: string;
  to: string;
  amount: string; // base units
  fee: string; // base units
  /** The wallet's account nonce for its first-time upgrade, or -1 when already upgraded. */
  upgradeNonce: number;
}

export interface GaslessEvmSignature {
  signature: string;
  authorization?: { r: string; s: string; yParity: number | string };
}

/** True when this build can sign gasless EVM sends (native fee rule included). */
export const canSignGaslessEvm = () => typeof native?.signGaslessEvm === 'function';
/**
 * True when THIS build's native fee rule takes the fee in `token` on `chainId`. Use it for any token added
 * after the first gasless builds (Tether Gold): older builds can sign gasless sends but refuse that token,
 * so `canSignGaslessEvm()` alone must never switch it on. False on builds without the list.
 */
export const canPayEvmFeeIn = (chainId: number, token: string): boolean => {
  if (typeof native?.gaslessEvmFeeTokens !== 'function') return false;
  try {
    return !!native.gaslessEvmFeeTokens()[String(chainId)]?.includes(token.toLowerCase());
  } catch {
    return false;
  }
};
/** This build lets one Face ID also sign up to two TRX energy payments (≤ 0.5 TRX each) in a gasless batch. */
export const canSignTronEnergyPayments = () => typeof native?.signsTronEnergyPayments === 'function';

export async function signGaslessEvm(id: string, coin: CoinType, typedData: string, request: GaslessEvmRequest, account?: number): Promise<GaslessEvmSignature> {
  if (!native?.signGaslessEvm) throw new Error('UNAVAILABLE: this app build cannot sign fee-free EVM transfers yet');
  return JSON.parse(await native.signGaslessEvm(id, coin, typedData, JSON.stringify(request), account)) as GaslessEvmSignature;
}

export interface SafeSignRequest {
  /** The Safe's address (the EIP-712 verifyingContract). */
  safe: string;
  chainId: number;
}

export interface SafeSignature {
  /** 65 bytes, v = 27/28, as Safe expects for an owner's ECDSA signature. */
  signature: string;
  /** The owner address that signed. */
  signer: string;
}

/** True when this build can sign Safe transactions (native Safe rule included). */
export const canSignSafe = () => typeof native?.signSafe === 'function';

export async function signSafe(id: string, coin: CoinType, typedData: string, request: SafeSignRequest, account?: number): Promise<SafeSignature> {
  if (!native?.signSafe) throw new Error('UNAVAILABLE: this app build cannot sign shared wallet transactions yet');
  return JSON.parse(await native.signSafe(id, coin, typedData, JSON.stringify(request), account)) as SafeSignature;
}

/**
 * What a Polymarket signature is for (SPEC §7.11). The native rule refuses anything that isn't exactly one of these.
 * - login: Polymarket's CLOB login (ClobAuth) for this wallet's own address.
 * - order: a Deposit Wallet order (ERC-7739 TypedDataSign over Order, signatureType 3); maker = signer = depositWallet.
 * - batch: a Deposit Wallet batch for Polymarket's relayer (setup approvals, claims, moves to this wallet).
 */
export interface PolymarketSignRequest {
  kind: 'login' | 'order' | 'batch';
  /** The user's Polymarket Deposit Wallet (order and batch). */
  depositWallet?: string;
  /** Orders: what the user is buying or selling, e.g. `Yes · Will X happen?` (added to the Face ID prompt, cut to 80 characters). */
  label?: string;
}

export interface PolymarketSignature {
  /** 65 bytes, v = 27/28. Orders: the ECDSA part; wrap it as ERC-7739 for signatureType 3. */
  signature: string;
  /** The wallet's own address (EOA) that signed. */
  signer: string;
  /** The Face ID prompt the native code showed, computed from the signed data. */
  prompt: string;
}

/** True when this build can sign for Polymarket (native Polymarket rule included). */
export const canSignPolymarket = () => typeof native?.signPolymarket === 'function';
/** Foxsafe's Polymarket builder code compiled into this build, or '' (none yet, or an older build). */
export const polymarketBuilderCode = (): string => (typeof native?.polymarketBuilderCode === 'function' ? native.polymarketBuilderCode() : '');

/** `typedData` is eth_signTypedData_v4 JSON (types include EIP712Domain; uints as decimal strings or numbers). */
export async function signPolymarket(id: string, coin: CoinType, typedData: string, request: PolymarketSignRequest, account?: number): Promise<PolymarketSignature> {
  if (!native?.signPolymarket) throw new Error('UNAVAILABLE: this app build cannot sign Polymarket yet');
  return JSON.parse(await native.signPolymarket(id, coin, typedData, JSON.stringify(request), account)) as PolymarketSignature;
}

/**
 * Who is asking and for which account (SPEC §7.9). `origin` is the site's host (and port), as shown to the user:
 * the in-app browser's real address, or the WalletConnect peer's verified URL. Sign-in messages must name it.
 */
export interface DappSignRequest {
  /** Build 22 on: JSON {lang} for the secure send screen (SPEC §7.13). */
  hint?: string;
  origin: string;
  /** The connected account: 0x… (EVM), base58 (Solana), T… (TRON). The native signer refuses any other. */
  address: string;
  /** EVM chain id (number or 0x hex). Typed data and transactions for another chain are refused. */
  chainId?: number | string;
  /** TRON only: the txID the user was shown (sha256 of raw data). */
  txID?: string;
}

/** True when this build has the dApp signing functions (native dApp rule included). */
export const canSignDapp = () => typeof native?.signDappMessage === 'function';

const dappUnavailable = () => new Error('UNAVAILABLE: this app build cannot sign for apps yet');

/** EVM personal_sign / TRON message: exact bytes as hex (readable text only). Returns 0x signature (v 27/28 on EVM). */
export async function signDappMessage(id: string, coin: CoinType, messageHex: string, request: DappSignRequest, account?: number): Promise<string> {
  if (!native?.signDappMessage) throw dappUnavailable();
  return native.signDappMessage(id, coin, messageHex, JSON.stringify(request), account);
}

/** EIP-712 typed data (eth_signTypedData_v4) as the dApp sent it. Returns 0x signature (v 27/28). */
export async function signDappTypedData(id: string, coin: CoinType, typedData: string, request: DappSignRequest, account?: number): Promise<string> {
  if (!native?.signDappTypedData) throw dappUnavailable();
  return native.signDappTypedData(id, coin, typedData, JSON.stringify(request), account);
}

/** EVM transaction (Trust Wallet Core SigningInput without a key, base64). Returns the SigningOutput (base64). */
export async function signDappEvm(id: string, coin: CoinType, input: string, request: DappSignRequest, account?: number): Promise<string> {
  if (!native?.signDappEvm) throw dappUnavailable();
  return native.signDappEvm(id, coin, input, JSON.stringify(request), account);
}

export interface DappSolanaSignature {
  /** base58 */
  signature: string;
  /** base64, only for kind 'transaction': the transaction with our signature filled in. */
  transaction?: string;
}

/** Solana message (readable text, base64 bytes) or whole serialized transaction (base64). */
export async function signDappSolana(id: string, kind: 'message' | 'transaction', payloadBase64: string, request: DappSignRequest, account?: number): Promise<DappSolanaSignature> {
  if (!native?.signDappSolana) throw dappUnavailable();
  return JSON.parse(await native.signDappSolana(id, kind, payloadBase64, JSON.stringify(request), account)) as DappSolanaSignature;
}

/** TRON transaction raw data (hex). Returns {signature (65 bytes hex), txID}. */
export async function signDappTron(id: string, rawDataHex: string, request: DappSignRequest, account?: number): Promise<{ signature: string; txID: string }> {
  if (!native?.signDappTron) throw dappUnavailable();
  return JSON.parse(await native.signDappTron(id, rawDataHex, JSON.stringify(request), account)) as { signature: string; txID: string };
}

/** True when this build has signAgentProof (build 23 on). Older builds have no safe way to sign the proof. */
export const canSignAgentProof = () => typeof native?.signAgentProof === 'function';

export interface AgentProofSignature {
  /** The address in the signed text, exactly as the native code derived it (EIP-55 case on EVM): send it verbatim. */
  address: string;
  /** EVM and TRON: 0x hex, 65 bytes, v = 27/28. Solana: base58. */
  signature: string;
}

/**
 * Proves to Foxsafe's server that this account owns its address on one network family, for an AI agent pairing
 * (SPEC §7.14). `coin`: 60 or any EVM coin, 195 (TRON) or 501 (Solana). `pairingId`: "pr_" + 22 characters. The
 * native code builds the text (agentProofText) from the address it derives; one Face ID "Connect an AI agent".
 */
export async function signAgentProof(id: string, coin: CoinType, pairingId: string, account?: number): Promise<AgentProofSignature> {
  if (!native?.signAgentProof) throw new Error('UNAVAILABLE: this app build cannot connect AI agents yet');
  return JSON.parse(await native.signAgentProof(id, coin, pairingId, account)) as AgentProofSignature;
}

export type TronMultisigRequest =
  | { kind: 'send'; account: string; permissionId: number }
  | { kind: 'setup'; account: string; permissionId: 0; owners: string[]; threshold: number };

export interface TronMultisigSignature {
  /** 65 bytes hex (r, s, recovery id), as TRON transactions carry it. */
  signature: string;
  signer: string;
  txID: string;
}

/** True when this build can sign TRON multisig (native rule included). */
export const canSignTronMultisig = () => typeof native?.signTronMultisig === 'function';

export async function signTronMultisig(id: string, rawDataHex: string, request: TronMultisigRequest, account?: number): Promise<TronMultisigSignature> {
  if (!native?.signTronMultisig) throw new Error('UNAVAILABLE: this app build cannot sign shared TRON accounts yet');
  return JSON.parse(await native.signTronMultisig(id, rawDataHex, JSON.stringify(request), account)) as TronMultisigSignature;
}

export interface GaslessSolanaRequest {
  /** Build 22 on: JSON {lang} for the secure send screen (SPEC §7.13). */
  hint?: string;
  to: string;
  mint: string;
  amount: string;
  fee: string;
  feePayer: string;
  blockhash: string;
  toIsTokenAccount: boolean;
  createRecipient: boolean;
  createFeeAccount: boolean;
  computeUnitLimit: string;
  computeUnitPrice: string;
}

export interface GoldSwapRule {
  version: number;
  /** Foxsafe's frozen address lookup table on Solana. */
  table: string;
  /** sha256 of the table's 31 compiled entries, as written in the source, and as computed on this phone right now. */
  tableHash: string;
  tableHashNow: string;
  /** Dollars per ounce. */
  builtPrice: number;
  hardCeiling: number;
  /** Smallest units (6 decimals): the most stablecoin in one buy, the most gold in one sale. */
  buyMax: string;
  saleMax: string;
  /** Basis points. */
  slippageMax: number;
  /** Base58: where the app puts the helper key and its account; native writes the real ones after Face ID. */
  placeholderKey: string;
  placeholderAccount: string;
  /** Self-test: this phone's derivation of the fee wallet's USDC account (classic Token) and PAX Gold account (Token-2022). */
  derivedClassic: string;
  derivedToken2022: string;
}

export interface GoldSwapRequest {
  /** JSON {lang, color} for the secure screen. */
  hint?: string;
  direction: 'buy' | 'sell';
  stable: 'USDC' | 'USDT';
  /** The receive account's balance before the swap, smallest units. Not used when the message creates that account. */
  balanceBefore: string;
}

export type GoldSwapVerdict =
  | { ok: true; direction: 'buy' | 'sell'; first: boolean; stable: 'USDC' | 'USDT'; user: string; amount: string; minimum: string; fee: string; level: 0 | 1 | 2 }
  | { ok: false; why: string };

export interface GoldSwapSigned {
  /** Base64: the message that was signed (the placeholders replaced). Send THIS one. */
  message: string;
  userSignature: string;
  helperSignature: string;
  helperKey: string;
}

/** True when this build carries the PAX Gold rule (a store build; an app update can't add it). */
export const canSignGoldSwapSolana = () =>
  typeof native?.signGoldSwapSolana === 'function' && typeof native?.goldSwapCheck === 'function' && typeof native?.goldSwapRule === 'function';

export function goldSwapRule(): GoldSwapRule | null {
  try {
    return native?.goldSwapRule?.() ?? null;
  } catch {
    return null;
  }
}

/** Would this phone sign it? The phone's own rule, not a copy: no screen, no Face ID, no key. */
export function goldSwapCheck(messageBase64: string, request: GoldSwapRequest): GoldSwapVerdict {
  if (!native?.goldSwapCheck) return { ok: false, why: 'this app build cannot swap PAX Gold yet' };
  try {
    return JSON.parse(native.goldSwapCheck(messageBase64, JSON.stringify(request))) as GoldSwapVerdict;
  } catch {
    return { ok: false, why: 'unreadable' };
  }
}

export async function signGoldSwapSolana(id: string, messageBase64: string, request: GoldSwapRequest, account?: number): Promise<GoldSwapSigned> {
  if (!native?.signGoldSwapSolana) throw new Error('UNAVAILABLE: this app build cannot swap PAX Gold yet');
  return JSON.parse(await native.signGoldSwapSolana(id, messageBase64, JSON.stringify(request), account)) as GoldSwapSigned;
}

export const canSignGaslessSolana = () => typeof native?.signGaslessSolana === 'function';

export async function signGaslessSolana(id: string, messageBase64: string, request: GaslessSolanaRequest, account?: number): Promise<string> {
  if (!native?.signGaslessSolana) throw new Error('UNAVAILABLE: this app build cannot sign fee-free Solana transfers yet');
  return native.signGaslessSolana(id, messageBase64, JSON.stringify(request), account);
}

/** True when this build can sign on Cosmos-family networks (THORChain, Cosmos Hub, Osmosis …). */
export const canSignCosmos = () => typeof native?.signCosmos === 'function';

export async function signCosmos(id: string, coin: CoinType, input: string, account?: number): Promise<string> {
  if (!native?.signCosmos) throw new Error('UNAVAILABLE: this app build cannot sign on this network yet');
  return native.signCosmos(id, coin, input, account);
}

/** True when this build signs XRP, Stellar, Polkadot, NEAR, TON, Aptos, Sui and Cardano natively (build 12). */
export const canSignNetwork = () => typeof native?.signNetwork === 'function';

export async function signNetwork(id: string, coin: CoinType, input: string, account?: number): Promise<string> {
  if (!native?.signNetwork) throw new Error('UNAVAILABLE: this app build cannot sign on this network yet');
  return native.signNetwork(id, coin, input, account);
}

/** True when this build has the backup password (backup file, later cloud backup). */
export const canBackupWithPassword = () => typeof native?.buildBackup === 'function';
/** True on Android builds that can keep the backup file in Downloads/Foxsafe. */
export const canSaveBackupFile = () => typeof native?.saveBackupFile === 'function';

/** True on iOS builds that can keep the backup in iCloud Drive. */
export const canUseICloud = () => typeof native?.cloudWrite === 'function';
export const canUseBiometricUnlock = () => typeof native?.unlockWithBiometrics === 'function';

export interface BiometricUnlockStatus {
  /** What the phone has: faceID, touchID (iPhone), fingerprint (Android) or none. */
  kind: 'faceID' | 'touchID' | 'fingerprint' | 'none';
  /** Set up on the phone and allowed for Foxsafe. */
  ready: boolean;
  /** Turned on in Foxsafe. */
  enabled: boolean;
}
/** ok, cancel (chose the passcode), lockout (too many tries), failed, changed (faces/fingers changed: now off), off, unavailable. */
export type BiometricUnlockResult = 'ok' | 'cancel' | 'lockout' | 'failed' | 'changed' | 'off' | 'unavailable';
