# P6-02 iPhone acceptance

Use the native `FinancialManager.ipa` from the **Build iPhone IPA** workflow. SideStore signs the unsigned device package during installation. Turn on Wi-Fi and LocalDevVPN to install it from **My Apps**. The app appears as **Financial Manager**. It uses a different bundle identifier from the earlier **Finance PoC** app, so both can stay installed.

1. Put the iPhone and the test server on the same local network. Install the test server's root certificate with **Settings → General → VPN & Device Management** and enable full trust for it under **Settings → General → About → Certificate Trust Settings**. Verify the server's `/health/ready` page in Safari. See [Apple's certificate instructions](https://support.apple.com/en-us/102390).
2. Open **Financial Manager** while online. Allow Local Network access if prompted. Enter the test server's HTTPS origin in **Адрес HTTPS** without the health-check path. Tap **Принять приглашение**, enter the one-time test invitation and choose a password of at least 12 characters. Wait for the home screen.
3. Keep the synthetic receipt QR visible on another screen. On the iPhone, turn on Airplane Mode and verify Wi-Fi is off. Open **+ → Сканировать чек**, grant camera access and aim at the QR. Expect **QR сохранён на телефоне.** and one **На телефоне** row. Scan it again and verify the row count stays at one.
4. Close the app from the app switcher. Reopen it with Airplane Mode still on. Allow the offline session check to finish, then open **Главная → Чеки на проверку**. Verify the same single **На телефоне** row.
5. Restore Wi-Fi and keep the app open on the receipts screen. Expect the local row to move to **На проверку**, followed by **Состав получен** on the fixture server. Open the receipt to verify the amount and one test item. Close and reopen the app online, then verify the receipt still appears once.

Record the iPhone model, iOS version, app build, and the result for camera recognition, the offline restart, and synchronization without a duplicate. This scenario uses the server's fixture provider and ends at receipt review.
