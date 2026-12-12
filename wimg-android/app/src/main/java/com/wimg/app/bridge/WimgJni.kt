package com.wimg.app.bridge

/**
 * Raw JNI declarations mapping to wimg_jni.c native methods.
 * Each function corresponds to a C ABI function in libwimg.
 */
object WimgJni {
    init {
        System.loadLibrary("wimg")
        System.loadLibrary("wimg-jni")
    }

    // Lifecycle
    external fun nativeInit(dbPath: String): Int
    external fun nativeClose()
    external fun nativeGetError(): String?

    // Transactions
    external fun nativeGetTransactions(): String?
    external fun nativeGetTransactionsFiltered(account: String): String?
    external fun nativeGetPending(account: String): String?
    external fun nativeGetUncategorized(account: String, from: Int, to: Int): String?
    external fun nativeSetCategory(id: String, category: Int): Int
    external fun nativeSetExcluded(id: String, excluded: Int): Int
    external fun nativeAutoCategorize(): Int

    // Summaries
    external fun nativeGetSummaryFiltered(year: Int, month: Int, account: String): String?

    // Import
    external fun nativeParseCsv(data: ByteArray): String?
    external fun nativeImportCsv(data: ByteArray): String?
    external fun nativeParseStatement(data: ByteArray): String?
    external fun nativeImportStatement(data: ByteArray): String?
    external fun nativeCsvColumns(data: ByteArray): String?
    external fun nativeCsvSaveMapping(data: ByteArray, date: Int, amount: Int, text: Int, name: Int, account: String): Int

    // Accounts
    external fun nativeGetAccounts(): String?
    external fun nativeSetAccountHidden(id: String, hidden: Int): Int
    external fun nativeUpdateAccount(json: String): Int

    // Recurring
    external fun nativeGetRecurring(): String?
    external fun nativeDetectRecurring(): Int
    external fun nativeGetRecurringPayments(id: String): String?

    // Snapshots

    // Undo/Redo
    external fun nativeUndo(): String?

    // Debts

    // Goals

    // Export
    external fun nativeExportCsv(): String?

    // Sync
    external fun nativeGetChanges(sinceTs: Long): String?
    external fun nativeApplyChanges(json: String): Int
    external fun nativeGetPeriods(today: Int, count: Int): String?
    external fun nativeGetSummaryRange(from: Int, to: Int, account: String): String?
    external fun nativeSetPeriodMode(mode: String, day: Int): Int
    external fun nativeSalaryAnswer(key: String, answer: Int): Int
    external fun nativeTouchDevice(json: String): Int
    external fun nativeGetDevices(): String?
    external fun nativeRemoveDevice(id: String): Int
    external fun nativeDeriveKey(syncKey: String): ByteArray?
    external fun nativeEncryptField(plaintext: String, key: ByteArray, nonce: ByteArray): String?
    external fun nativeDecryptField(ciphertext: String, key: ByteArray): String?

    // FinTS
    external fun nativeSetHttpCallback(callback: Any)
    /** [lock] has `release(): Int` and `reacquire(Int)` (LibWimg.BankLock). */
    external fun nativeSetLockCallbacks(lock: Any)
    external fun nativeFintsConnect(json: String): String?
    external fun nativeFintsSendTan(json: String): String?
    external fun nativeFintsFetch(json: String): String?
    external fun nativeFintsGetBanks(): String?
    external fun nativeFintsGetTanMedia(): String?
    external fun nativeFintsSetTanMedium(json: String): String?
    /** "app\nstep\nerror" → {"to","subject","body"}: the scrubbed bank error report. */
    external fun nativeFintsReport(text: String): String?

    // Practice and tours ("Zeig's mir", docs/show-me-tours.md)
    external fun nativePracticeBegin(dir: String): Int
    external fun nativePracticeEnd()
    external fun nativeSeedDemo(todayYmd: Int): Int
    external fun nativeTourList(): String?
    external fun nativeTourGet(id: String): String?
    external fun nativeTourStep(id: String, step: Int, event: String): Int

    // Rules + manual entries
    external fun nativeGetRules(): String?
    external fun nativeDeleteRule(id: Long, reset: Int): Int
    external fun nativeAddManualTransaction(date: String, description: String, amountCents: Long, category: Int, account: String): Int
    external fun nativeDeleteTransaction(id: String): Int
    external fun nativeUpdateManualTransaction(id: String, date: String, description: String, amountCents: Long, category: Int, account: String): Int

    // Recurring: user decisions
    external fun nativeSetRecurringHidden(id: String, hidden: Int): Int
    external fun nativeEditRecurring(id: String, name: String, category: Int, interval: String, fixedCents: Long): Int
    external fun nativeAcceptRecurringPrice(id: String): Int
    external fun nativeSetRecurringOneoff(patternId: String, txId: String, oneoff: Int): Int
}
