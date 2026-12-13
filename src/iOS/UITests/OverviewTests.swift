import XCTest

final class OverviewTests: XCTestCase {
    @MainActor
    func testBudgetsSaveOverspendingAndConfirmCoverage() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_BUDGETS_PASSWORD"])
        let app = configuredApp()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-budgets", "FM_UI_PASSWORD": password,
                                 "FM_UI_BUDGET_AMOUNT": "1000", "FM_UI_LEDGER_AMOUNT": "1500"]
        app.launch()
        submit(in: app)
        let budgets = app.buttons["tab-budgets"]
        XCTAssertTrue(budgets.waitForExistence(timeout: 20))
        budgets.tap()
        let create = app.buttons["budget-create"]
        XCTAssertTrue(create.waitForExistence(timeout: 15))
        create.tap()
        let name = app.textFields["budget-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Travel")
        app.buttons["budget-save"].tap()
        let allocate = app.buttons["budget-allocate-Travel"]
        XCTAssertTrue(allocate.waitForExistence(timeout: 20))
        allocate.tap()
        let confirm = app.buttons["budget-move-confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let balance = app.staticTexts["budget-balance-Travel"]
        let allocated = NSPredicate { _, _ in balance.exists && balance.label.filter(\.isNumber) == "100000" }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: allocated, object: nil)], timeout: 20), .completed)

        app.buttons["tab-add"].tap()
        app.descendants(matching: .any)["add-expense"].firstMatch.tap()
        let budget = app.descendants(matching: .any)["ledger-budget-picker"].firstMatch
        XCTAssertTrue(budget.waitForExistence(timeout: 15))
        budget.tap()
        app.buttons["Travel"].tap()
        let category = app.descendants(matching: .any)["ledger-category-picker"].firstMatch
        category.tap()
        app.buttons["Транспорт"].tap()
        app.buttons["ledger-save"].tap()

        let deficit = app.staticTexts["budget-deficit"]
        XCTAssertTrue(deficit.waitForExistence(timeout: 20))
        XCTAssertEqual(deficit.label.filter(\.isNumber), "50000")
        app.buttons["budget-cover"].tap()
        let reserve = app.descendants(matching: .any)["budget-cover-Резерв"].firstMatch
        XCTAssertTrue(reserve.waitForExistence(timeout: 15))
        app.buttons["Отмена"].tap()
        XCTAssertTrue(deficit.waitForExistence(timeout: 5))
        app.buttons["budget-cover"].tap()
        XCTAssertTrue(reserve.waitForExistence(timeout: 15))
        reserve.tap()
        let settled = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: deficit)], timeout: 20), .completed)
        XCTAssertTrue(allocate.exists)
        signOut(app)
        XCTAssertTrue(app.buttons["toggle-invitation"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testBankStatementCanBeReviewedAndPosted() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_BANK_PASSWORD"])
        let app = configuredApp()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-bank", "FM_UI_PASSWORD": password]
        app.launch()
        if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        let operations = app.buttons["tab-operations"]
        XCTAssertTrue(operations.waitForExistence(timeout: 15))
        defer {
            app.terminate()
            app.launch()
            if app.buttons["tab-home"].waitForExistence(timeout: 15) { signOut(app) }
        }
        operations.tap()
        let statements = app.buttons["bank-statements"]
        guard statements.waitForExistence(timeout: 10) else { XCTFail("Bank statements sheet missing"); return }
        statements.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "bank-statement-")).firstMatch
        guard row.waitForExistence(timeout: 15) else { XCTFail("Staged bank statement missing"); return }
        row.tap()
        let post = app.buttons["Учесть покупки без совпадений (1)"]
        guard post.waitForExistence(timeout: 15) else { XCTFail("Unmatched purchase action missing"); return }
        post.tap()
        XCTAssertTrue(post.waitForNonExistence(timeout: 15))
    }

    @MainActor
    func testMailReceiptsCanBeSyncedTwice() {
        let app = launchApp()
        let inbox = app.buttons["receipt-inbox"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 20))
        inbox.tap()
        let sync = app.buttons["receipt-mail-sync"]
        guard sync.waitForExistence(timeout: 15) else { XCTFail("Mail sync action missing"); return }
        sync.tap()
        let count = app.staticTexts["receipt-mail-imported-value"]
        let imported = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "3"), object: count)
        XCTAssertEqual(XCTWaiter.wait(for: [imported], timeout: 20), .completed, app.debugDescription)
        XCTAssertTrue(sync.waitForExistence(timeout: 15))
        sync.tap()
        XCTAssertTrue(sync.waitForNonExistence(timeout: 10))
        XCTAssertTrue(sync.waitForExistence(timeout: 15))
        XCTAssertEqual(count.label, "3")
    }

    @MainActor
    func testImportedFamilyReceiptUsesExistingDebit() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_MIXED_PASSWORD"])
        let app = configuredApp()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-mixed", "FM_UI_PASSWORD": password,
            "FM_UI_RECEIPT_QR": "t=20261201T1300&s=1000.00&fn=9999999999999999&i=50&fp=2&n=1"]
        app.launch()
        if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        let inbox = app.buttons["receipt-inbox"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 20))
        inbox.tap()
        app.buttons["receipt-test-scan"].tap()
        let ready = app.descendants(matching: .any)["receipt-row-ready"].firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 25))
        ready.tap()
        let allocate = app.buttons["receipt-family-allocation"]
        if !allocate.isHittable { app.swipeUp() }
        allocate.tap()
        let family = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Receipt family fixture")).firstMatch
        XCTAssertTrue(family.waitForExistence(timeout: 10))
        family.tap()
        let bank = app.segmentedControls.buttons["Семейная"]
        XCTAssertTrue(bank.waitForExistence(timeout: 15))
        bank.tap()
        let match = app.descendants(matching: .any)["receipt-payment-match"].firstMatch
        guard match.waitForExistence(timeout: 15) else {
            XCTFail("Family payment choices missing. Selected: \(bank.isSelected)\n\(app.debugDescription)")
            return
        }
        match.tap()
        let original = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "ab10c2")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        original.tap()

        let recipient = app.descendants(matching: .any)["purchase-assignee-Энергетик"].firstMatch
        app.swipeUp()
        XCTAssertTrue(recipient.waitForExistence(timeout: 10))
        recipient.tap()
        app.buttons["simulator-mixed"].tap()
        app.swipeUp()
        let save = app.buttons["Сохранить покупку"]
        if !save.isHittable { app.swipeUp() }
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(app.staticTexts["Покупка учтена"].waitForExistence(timeout: 20))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 15))
        signOut(app)
    }

    @MainActor
    func testReceiptQrSurvivesOfflineRestartAndPostsOneExpense() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_RECEIPT_PASSWORD"])
        let app = configuredApp()
        let qr = "t=20261201T1300&s=12.34&fn=9999999999999999&i=42&fp=2&n=1"
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-receipt", "FM_UI_PASSWORD": password]
        app.launch()
        if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        let inbox = app.buttons["receipt-inbox"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 20))
        app.terminate()

        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline", "FM_UI_RECEIPT_QR": qr]
        app.launch()
        XCTAssertTrue(inbox.waitForExistence(timeout: 20))
        inbox.tap()
        let scan = app.buttons["receipt-test-scan"]
        XCTAssertTrue(scan.waitForExistence(timeout: 10))
        scan.tap()
        scan.tap()
        XCTAssertTrue(app.staticTexts["receipt-local"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: "receipt-local").count, 1)

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "slow-offline"]
        app.launch()
        XCTAssertTrue(inbox.waitForExistence(timeout: 15))
        inbox.tap()
        XCTAssertTrue(app.staticTexts["receipt-local"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: "receipt-local").count, 1)
        app.terminate()

        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(inbox.waitForExistence(timeout: 15))
        inbox.tap()
        let ready = app.descendants(matching: .any)["receipt-row-ready"].firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 25))
        ready.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Тестовый товар")).firstMatch.exists)
        let confirm = app.buttons["Подтвердить покупку"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: confirm)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed)
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Покупка учтена"].waitForExistence(timeout: 15))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 15))
        signOut(app)
    }

    @MainActor
    func testCalculatedIncomeSurvivesOfflineConfirmation() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_INCOME_PASSWORD"])
        let app = configuredApp()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-income", "FM_UI_PASSWORD": password,
                                 "FM_UI_LEDGER_AMOUNT": "100,01"]
        app.launch()
        if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        for offline in [false, true] {
            if offline {
                app.terminate()
                app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline", "FM_UI_LEDGER_AMOUNT": "100,01"]
                app.launch()
            }
            XCTAssertTrue(app.buttons["tab-add"].waitForExistence(timeout: 20))
            app.buttons["tab-add"].tap()
            app.descendants(matching: .any)["add-income"].firstMatch.tap()
            let source = app.descendants(matching: .any)["income-source"].firstMatch
            XCTAssertTrue(source.waitForExistence(timeout: 15))
            source.tap()
            XCTAssertTrue(app.buttons["Salary"].waitForExistence(timeout: 10))
            app.buttons["Salary"].tap()
            let savings = app.staticTexts["income-share-Savings"]
            XCTAssertTrue(savings.waitForExistence(timeout: 10))
            XCTAssertEqual(savings.label.filter(\.isNumber), "5001")
            XCTAssertEqual(app.staticTexts["income-share-Daily"].label.filter(\.isNumber), "5000")
            // The form can report a hittable button while it is clipped at the bottom of the sheet.
            app.swipeUp()
            let action = app.buttons[offline ? "ledger-save" : "income-cancel"]
            XCTAssertTrue(action.isEnabled)
            XCTAssertTrue(action.isHittable)
            action.tap()
            guard app.buttons["ledger-save"].waitForNonExistence(timeout: 10) else {
                XCTFail("Income form stayed open after \(offline ? "confirmation" : "cancellation")")
                return
            }
            if !offline { continue }
            app.buttons["tab-operations"].tap()
            XCTAssertTrue(app.staticTexts["ledger-status-local"].waitForExistence(timeout: 10))
        }
        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(app.buttons["tab-operations"].waitForExistence(timeout: 15))
        app.buttons["tab-operations"].tap()
        XCTAssertTrue(app.staticTexts["ledger-status-server"].waitForExistence(timeout: 20))
        signOut(app)
        XCTAssertTrue(app.buttons["toggle-invitation"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testPersonalOverviewAndFirstAccountThroughHTTPS() throws {
        let personalPassword = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_PERSONAL_PASSWORD"])
        let emptyPassword = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_EMPTY_PASSWORD"])
        let app = configuredApp()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-personal", "FM_UI_PASSWORD": personalPassword]
        app.launch()
        if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        let balance = app.descendants(matching: .any)["overview-balance"].firstMatch
        guard balance.waitForExistence(timeout: 20) else {
            XCTFail("No balance after HTTPS request. Visible text: \(app.staticTexts.allElementsBoundByIndex.map(\.label))")
            return
        }
        XCTAssertEqual(balance.label.filter(\.isNumber), "150100")
        let income = app.descendants(matching: .any)["overview-month-income"].firstMatch
        let expenses = app.descendants(matching: .any)["overview-month-expense"].firstMatch
        XCTAssertEqual(income.label.filter(\.isNumber), "125000")
        XCTAssertEqual(expenses.label.filter(\.isNumber), "24900")

        let purchase = app.descendants(matching: .any)["journal-operation-f6000002-65d4-4680-affa-7ce27a6078db"].firstMatch
        XCTAssertTrue(purchase.exists)
        XCTAssertTrue(purchase.label.contains("Расход"))
        XCTAssertTrue(purchase.label.filter(\.isNumber).hasSuffix("24900"))
        let purchaseAmount = purchase.label.components(separatedBy: ", ").last ?? ""
        XCTAssertTrue(purchaseAmount.contains("-") || purchaseAmount.contains("−"))
        let journal = app.buttons["tab-operations"]
        journal.tap()
        XCTAssertTrue(purchase.waitForExistence(timeout: 15))
        signOut(app)

        app.terminate()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-first-account", "FM_UI_PASSWORD": emptyPassword]
        app.launch()
        submit(in: app)
        let create = app.buttons["overview-create-account"]
        guard create.waitForExistence(timeout: 20) else { XCTFail("First account action missing"); return }
        XCTAssertFalse(balance.exists)
        XCTAssertFalse(purchase.exists)
        create.tap()
        let name = app.textFields["first-account-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("First account")
        let save = app.buttons["Сохранить счёт"]
        if !save.isHittable { app.swipeUp() }
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(balance.waitForExistence(timeout: 20))
        XCTAssertEqual(balance.label.filter(\.isNumber), "000")
        XCTAssertFalse(purchase.exists)
        XCTAssertFalse(create.exists)
        signOut(app)
    }

    @MainActor
    func testPersonalHomePreferencesSurviveRestartAndAccountSwitch() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_PREFERENCES_PASSWORD"])
        let otherPassword = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_OVERVIEW_PASSWORD"])
        let app = configuredApp()
        let amount = app.descendants(matching: .any)["overview-balance"].firstMatch
        let title = app.staticTexts["overview-metric"]
        let eye = app.buttons["overview-toggle-amounts"]
        let receipt = app.buttons["receipt-inbox"]
        let month = app.staticTexts["За этот месяц"]
        let recent = app.staticTexts["Последние операции"]

        func logIn(_ login: String, _ password: String) {
            app.launchEnvironment = ["FM_UI_LOGIN": login, "FM_UI_PASSWORD": password]
            app.launch()
            if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
            submit(in: app)
        }

        func openPreferences() {
            app.buttons["open-settings"].tap()
            let entry = app.descendants(matching: .any)["open-home-preferences"].firstMatch
            XCTAssertTrue(entry.waitForExistence(timeout: 10))
            entry.tap()
        }

        logIn("simulator-preferences", password)
        XCTAssertTrue(amount.waitForExistence(timeout: 20))
        XCTAssertEqual(amount.label.filter(\.isNumber), "150100")
        openPreferences()
        let picker = app.descendants(matching: .any)["home-metric-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.tap()
        app.buttons["Свободно для выделения"].tap()
        let up = app.buttons["home-up-recent"]
        if !up.isHittable { app.swipeUp() }
        up.tap()
        up.tap()
        let receiptSwitch = app.switches["home-widget-receipts"]
        XCTAssertEqual(receiptSwitch.value as? String, "1")
        receiptSwitch.tap()
        XCTAssertEqual(receiptSwitch.value as? String, "0")
        app.buttons["close-home-preferences"].tap()

        XCTAssertTrue(amount.waitForExistence(timeout: 20))
        XCTAssertEqual(title.label, "Свободно для выделения")
        XCTAssertEqual(amount.label.filter(\.isNumber), "130100")
        XCTAssertFalse(receipt.exists)
        XCTAssertTrue(recent.exists && month.exists)
        XCTAssertLessThan(recent.frame.minY, month.frame.minY)
        eye.tap()
        XCTAssertEqual(amount.label, "Сумма скрыта")
        let monthlyIncome = app.descendants(matching: .any)["overview-month-income"].firstMatch
        XCTAssertTrue(monthlyIncome.label.contains("Сумма скрыта"))
        XCTAssertFalse(monthlyIncome.label.contains(where: \.isNumber))
        let expense = app.descendants(matching: .any)["journal-operation-f6000002-65d4-4680-affa-7ce27a6078db"].firstMatch
        XCTAssertTrue(expense.label.contains("Сумма скрыта"))
        XCTAssertFalse(expense.label.filter(\.isNumber).hasSuffix("24900"))

        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(amount.waitForExistence(timeout: 20))
        XCTAssertEqual(title.label, "Свободно для выделения")
        XCTAssertEqual(amount.label, "Сумма скрыта")
        XCTAssertFalse(receipt.exists)
        XCTAssertLessThan(recent.frame.minY, month.frame.minY)
        signOut(app)
        app.terminate()

        logIn("simulator-overview", otherPassword)
        XCTAssertTrue(amount.waitForExistence(timeout: 20))
        XCTAssertEqual(title.label, "Личный баланс")
        XCTAssertFalse(amount.label.filter(\.isNumber).isEmpty)
        XCTAssertTrue(receipt.exists && month.exists && recent.exists)
        XCTAssertLessThan(month.frame.minY, recent.frame.minY)
        signOut(app)
        app.terminate()

        logIn("simulator-preferences", password)
        XCTAssertTrue(amount.waitForExistence(timeout: 20))
        XCTAssertEqual(amount.label, "Сумма скрыта")
        XCTAssertEqual(title.label, "Свободно для выделения")
        XCTAssertFalse(receipt.exists)
        openPreferences()
        XCTAssertEqual(receiptSwitch.value as? String, "0")
        receiptSwitch.tap()
        XCTAssertEqual(receiptSwitch.value as? String, "1")
        app.buttons["close-home-preferences"].tap()
        XCTAssertTrue(receipt.waitForExistence(timeout: 15))
        guard amount.waitForExistence(timeout: 15) else { XCTFail("Overview missing after editing widgets"); return }
        eye.tap()
        XCTAssertEqual(amount.label.filter(\.isNumber), "130100")
        signOut(app)
    }

    @MainActor
    func testPersonalStatisticsUsesOwnLedger() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_PERSONAL_PASSWORD"])
        let secondPassword = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_OVERVIEW_PASSWORD"])
        let app = configuredApp()
        let analytics = app.buttons["tab-analytics"]
        let income = app.descendants(matching: .any)["statistics-income"].firstMatch
        let expense = app.descendants(matching: .any)["statistics-expense"].firstMatch
        let category = app.descendants(matching: .any)["statistics-category-Transport"].firstMatch

        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-personal", "FM_UI_PASSWORD": password]
        app.launch()
        if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        guard analytics.waitForExistence(timeout: 15) else { XCTFail("Analytics tab missing"); return }
        analytics.tap()
        guard income.waitForExistence(timeout: 15) else { XCTFail("Statistics report missing"); return }
        XCTAssertTrue(app.descendants(matching: .any)["statistics-from"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["statistics-to"].firstMatch.exists)
        XCTAssertEqual(income.label.filter(\.isNumber), "125000")
        XCTAssertEqual(expense.label.filter(\.isNumber), "24900")
        XCTAssertEqual(category.label.filter(\.isNumber), "24900")
        signOut(app)

        app.terminate()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-overview", "FM_UI_PASSWORD": secondPassword]
        app.launch()
        submit(in: app)
        guard analytics.waitForExistence(timeout: 15) else { XCTFail("Analytics tab missing for second account"); return }
        analytics.tap()
        guard expense.waitForExistence(timeout: 15) else { XCTFail("Second account report missing"); return }
        XCTAssertEqual(expense.label.filter(\.isNumber), "000")
        XCTAssertFalse(category.exists)
        signOut(app)
    }

    @MainActor
    func testFamilyShowsSharedAccountWithoutPersonalOverview() {
        let app = launchApp()
        let balance = app.staticTexts["family-balance"]
        XCTAssertTrue(app.segmentedControls.buttons["Семейные"].waitForExistence(timeout: 20))
        app.segmentedControls.buttons["Семейные"].tap()
        XCTAssertTrue(balance.waitForExistence(timeout: 20))
        XCTAssertEqual(balance.label.filter(\.isNumber), "15000")
        XCTAssertFalse(app.descendants(matching: .any)["overview-balance"].firstMatch.exists)
        XCTAssertTrue(app.buttons["family-movement"].exists)
        let purchases = app.buttons["family-purchases"]
        if !purchases.isHittable { app.swipeUp() }
        purchases.tap()
        let familyShare = app.staticTexts["purchase-family-share"]
        XCTAssertTrue(familyShare.waitForExistence(timeout: 15))
        XCTAssertEqual(familyShare.label.filter(\.isNumber), "70000")
        XCTAssertTrue(app.buttons["add-shared-purchase"].exists)
        app.buttons["close-family-purchases"].tap()
    }

    @MainActor
    func testNavigationSpacesAndAppearance() {
        let app = launchApp()
        let balance = app.descendants(matching: .any)["overview-balance"].firstMatch
        XCTAssertTrue(balance.waitForExistence(timeout: 20))

        for (tab, title) in [("operations", "Операции"), ("budgets", "Бюджеты"),
                             ("analytics", "Аналитика"), ("home", "Главная")] {
            app.buttons["tab-\(tab)"].tap()
            XCTAssertEqual(app.staticTexts["section-heading"].label, title)
        }

        app.segmentedControls.buttons["Семейные"].tap()
        XCTAssertFalse(balance.exists)
        app.segmentedControls.buttons["Личные"].tap()
        XCTAssertTrue(balance.waitForExistence(timeout: 5))

        chooseTheme("light", in: app)
        attach("Home light", from: app)
        app.buttons["tab-add"].tap()
        for action in ["receipt", "expense", "income", "transfer"] {
            XCTAssertTrue(app.descendants(matching: .any)["add-\(action)"].firstMatch.waitForExistence(timeout: 5))
        }
        attach("Add menu light", from: app)
        app.buttons["close-add"].tap()
        XCTAssertEqual(app.staticTexts["section-heading"].label, "Главная")

        chooseTheme("dark", in: app)
        attach("Home dark", from: app)
        app.terminate()
        app.launch()
        XCTAssertTrue(balance.waitForExistence(timeout: 20))
        app.buttons["open-settings"].tap()
        XCTAssertTrue(app.buttons["theme-dark"].isSelected)
        XCTAssertTrue(app.buttons["theme-system"].exists)
        app.buttons["theme-system"].tap()
        XCTAssertTrue(app.buttons["theme-system"].isSelected)
        app.buttons["close-settings"].tap()
    }

    @MainActor
    func testInvitationSessionSurvivesRestartAndLogout() throws {
        let code = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_MOBILE_CODE"])
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_MOBILE_PASSWORD"])
        let app = configuredApp()
        app.launchEnvironment = ["FM_UI_INVITATION": code, "FM_UI_PASSWORD": password]
        app.launch()
        let toggle = app.buttons["toggle-invitation"]
        if !toggle.waitForExistence(timeout: 3) {
            signOut(app)
        }
        XCTAssertTrue(app.secureTextFields["invitation-code"].waitForExistence(timeout: 10))
        submit(in: app)
        guard app.buttons["tab-home"].waitForExistence(timeout: 15) else {
            XCTFail("Invitation was not accepted. Visible text: \(app.staticTexts.allElementsBoundByIndex.map(\.label))")
            return
        }

        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 15))
        XCTAssertFalse(toggle.exists)
        signOut(app)
        XCTAssertTrue(toggle.waitForExistence(timeout: 15))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed)

        app.terminate()
        app.launch()
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["tab-home"].exists)
        app.terminate()
        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-session", "FM_UI_PASSWORD": password]
        app.launch()
        submit(in: app)
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 15))
        signOut(app)
    }

    @MainActor
    func testFirstExpenseCreatesAccountAndRetriesOfflineWithoutDuplicate() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_FIRST_EXPENSE_PASSWORD"])
        let app = configuredApp()
        let operations = app.buttons["tab-operations"]
        let add = app.buttons["tab-add"]
        let accountName = "First expense account"
        let picker = app.descendants(matching: .any)["ledger-from-account"].firstMatch
        let amount = app.textFields["ledger-amount"]
        let local = app.staticTexts["ledger-status-local"]

        func openExpense() {
            add.tap()
            app.descendants(matching: .any)["add-expense"].firstMatch.tap()
        }

        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-first-expense", "FM_UI_PASSWORD": password]
        app.launch()
        if app.buttons["tab-home"].waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        guard add.waitForExistence(timeout: 20) else { XCTFail("Add menu unavailable"); return }
        openExpense()
        let name = app.textFields["first-account-name"]
        guard name.waitForExistence(timeout: 20) else { XCTFail("Expense did not open first account form"); return }
        name.tap()
        name.typeText(accountName)
        let saveAccount = app.buttons["Сохранить счёт"]
        if !saveAccount.isHittable { app.swipeUp() }
        saveAccount.tap()
        guard amount.waitForExistence(timeout: 20) else { XCTFail("Expense form did not reopen"); return }
        XCTAssertTrue(picker.label.contains(accountName) || (picker.value as? String) == accountName)

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline", "FM_UI_LEDGER_AMOUNT": "12,34"]
        app.launch()
        guard add.waitForExistence(timeout: 20) else { XCTFail("No session after offline launch"); return }
        openExpense()
        let save = app.buttons["ledger-save"]
        guard save.waitForExistence(timeout: 15) else { XCTFail("Created account missing from offline cache"); return }
        XCTAssertTrue(picker.label.contains(accountName) || (picker.value as? String) == accountName)
        XCTAssertFalse(app.descendants(matching: .any)["ledger-budget-picker"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["ledger-category-picker"].firstMatch.exists)
        XCTAssertTrue(save.isEnabled)
        save.tap()
        operations.tap()
        XCTAssertTrue(local.waitForExistence(timeout: 15))

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline"]
        app.launch()
        guard operations.waitForExistence(timeout: 20) else { XCTFail("Operations missing after offline restart"); return }
        operations.tap()
        XCTAssertTrue(local.waitForExistence(timeout: 15))

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "drop-response"]
        app.launch()
        guard operations.waitForExistence(timeout: 20) else { XCTFail("Operations missing after reconnect"); return }
        operations.tap()
        XCTAssertTrue(app.staticTexts["ledger-sync-delayed"].waitForExistence(timeout: 20))
        XCTAssertTrue(local.exists)

        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        guard operations.waitForExistence(timeout: 20) else { XCTFail("Operations missing before retry"); return }
        operations.tap()
        XCTAssertTrue(app.staticTexts["ledger-status-server"].waitForExistence(timeout: 25))
        XCTAssertFalse(local.exists)
        signOut(app)
    }

    @MainActor
    func testOfflineBalanceUpdatesAndExpenseCanBeReversed() throws {
        let password = try XCTUnwrap(ProcessInfo.processInfo.environment["FM_OFFLINE_BALANCE_PASSWORD"])
        let app = configuredApp()
        let balance = app.staticTexts["overview-balance"]
        let home = app.buttons["tab-home"]
        let journal = app.buttons["tab-operations"]

        func expectBalance(_ digits: String) {
            let pattern = "^\\D*" + digits.map(String.init).joined(separator: "\\D*") + "\\D*$"
            let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label MATCHES %@", pattern), object: balance)
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 15), .completed)
        }

        app.launchEnvironment = ["FM_UI_LOGIN": "simulator-offline-balance", "FM_UI_PASSWORD": password]
        app.launch()
        if home.waitForExistence(timeout: 3) { signOut(app) }
        submit(in: app)
        XCTAssertTrue(balance.waitForExistence(timeout: 20))
        expectBalance("1900000")

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline", "FM_UI_LEDGER_AMOUNT": "1000"]
        app.launch()
        XCTAssertTrue(balance.waitForExistence(timeout: 15))
        expectBalance("1900000")
        app.buttons["tab-add"].tap()
        app.descendants(matching: .any)["add-expense"].firstMatch.tap()
        let save = app.buttons["ledger-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 15) && save.isEnabled)
        save.tap()
        expectBalance("1800000")

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline"]
        app.launch()
        XCTAssertTrue(balance.waitForExistence(timeout: 15))
        expectBalance("1800000")
        journal.tap()
        let queuedExpense = app.buttons["open-queued-expense"]
        XCTAssertTrue(queuedExpense.waitForExistence(timeout: 10))
        queuedExpense.tap()
        app.buttons["operation-reverse"].tap()
        app.alerts.buttons["Подтвердить отмену"].tap()
        home.tap()
        expectBalance("1900000")

        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(journal.waitForExistence(timeout: 15))
        journal.tap()
        let delivered = app.staticTexts.matching(identifier: "ledger-status-server")
        let bothDelivered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: delivered)
        XCTAssertEqual(XCTWaiter.wait(for: [bothDelivered], timeout: 25), .completed)
        home.tap()
        expectBalance("1900000")
        signOut(app)
    }

    @MainActor
    func testOfflineOperationSurvivesRestartAndRetriesLostResponse() {
        let app = launchApp()
        XCTAssertTrue(app.buttons["tab-add"].waitForExistence(timeout: 20))
        app.buttons["tab-add"].tap()
        app.descendants(matching: .any)["add-income"].firstMatch.tap()
        XCTAssertTrue(app.textFields["ledger-amount"].waitForExistence(timeout: 15))

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline", "FM_UI_LEDGER_AMOUNT": "12,34"]
        app.launch()
        XCTAssertTrue(app.buttons["tab-add"].waitForExistence(timeout: 15))
        app.buttons["tab-add"].tap()
        app.descendants(matching: .any)["add-income"].firstMatch.tap()
        let save = app.buttons["ledger-save"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: save)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 15), .completed)
        save.tap()
        app.buttons["tab-operations"].tap()
        let pending = app.staticTexts["ledger-status-local"]
        XCTAssertTrue(pending.waitForExistence(timeout: 10))

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "offline"]
        app.launch()
        XCTAssertTrue(app.buttons["tab-operations"].waitForExistence(timeout: 15))
        app.buttons["tab-operations"].tap()
        XCTAssertTrue(pending.waitForExistence(timeout: 10))

        app.terminate()
        app.launchEnvironment = ["FM_UI_LEDGER_FAULT": "drop-response"]
        app.launch()
        XCTAssertTrue(app.buttons["tab-operations"].waitForExistence(timeout: 15))
        app.buttons["tab-operations"].tap()
        XCTAssertTrue(app.staticTexts["ledger-sync-delayed"].waitForExistence(timeout: 15))
        XCTAssertTrue(pending.exists)

        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        XCTAssertTrue(app.buttons["tab-operations"].waitForExistence(timeout: 15))
        app.buttons["tab-operations"].tap()
        XCTAssertTrue(app.staticTexts["ledger-status-server"].waitForExistence(timeout: 20))
        XCTAssertFalse(pending.exists)
    }

    @MainActor
    private func launchApp() -> XCUIApplication {
        let app = configuredApp()
        if let password = ProcessInfo.processInfo.environment["FM_OVERVIEW_PASSWORD"] {
            app.launchEnvironment = ["FM_UI_LOGIN": "simulator-overview", "FM_UI_PASSWORD": password]
        }
        app.launch()
        if app.buttons["submit-session"].waitForExistence(timeout: 3) { submit(in: app) }
        app.launchEnvironment = [:]
        return app
    }

    @MainActor
    private func configuredApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-developmentServer", "https://127.0.0.1:9443",
                               "-AppleLocale", "ru_RU", "-AppleLanguages", "(ru)"]
        return app
    }

    @MainActor
    private func submit(in app: XCUIApplication) {
        let button = app.buttons["submit-session"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed)
        button.tap()
    }

    @MainActor
    private func signOut(_ app: XCUIApplication) {
        app.buttons["open-settings"].tap()
        let logout = app.buttons["logout-session"]
        XCTAssertTrue(logout.waitForExistence(timeout: 5))
        logout.tap()
    }

    @MainActor
    private func chooseTheme(_ theme: String, in app: XCUIApplication) {
        app.buttons["open-settings"].tap()
        let option = app.buttons["theme-\(theme)"]
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
        XCTAssertTrue(option.isSelected)
        app.buttons["close-settings"].tap()
    }

    @MainActor
    private func attach(_ name: String, from app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
