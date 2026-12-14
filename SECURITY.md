# 安全性

## 回報問題

發現安全問題時，請用 GitHub 的 [Private vulnerability reporting](https://github.com/Willy19928/ntut-vpn-windows/security/advisories/new) 私下回報，不要開公開 issue。回報時請不要附上 VPN 帳號、密碼或完整的連線紀錄。

## 設計範圍

- 密碼只在執行期間以 `SecureString` 留在記憶體，透過 stdin 交給 OpenConnect，不寫入命令列、檔案或紀錄。這可以減少暴露，但不保證密碼永遠不會出現在程序記憶體中。
- 1.2.7 起預設寫入診斷紀錄 `%LOCALAPPDATA%\NTUT-VPN\logs\ntut-vpn.log`（最多 256 KB 兩份，資料夾只有目前使用者、SYSTEM 與 Administrators 可存取），加 `-NoLog` 可關閉：
  - **會記錄**：時間、通道模式、各階段耗時、重連與斷線事件、OpenConnect 結束代碼，以及每輪結束時最後 30 行 OpenConnect 輸出。
  - **OpenConnect 輸出寫入前會遮蔽**（程式自己的狀態訊息不含這類資料，只遮帳號）：名稱含 cookie、token、auth、session、pass、key、user 等的參數值、Cookie／Authorization 標頭、網址查詢字串、24 字元以上像金鑰的字串，以及 VPN 帳號。
  - **不會記錄**：密碼（從不出現在 OpenConnect 輸出中）與帳號。遮蔽依規則比對，回報問題附上紀錄前仍請自行看過一次。
- 1.2.8 起會刪除 `HKLM\...\Tcpip\Parameters\Interfaces` 底下本工具介面留下的空機碼；只刪 `adapters.txt` 記錄的 GUID，且必須是空的、擁有者為 Administrators、已沒有介面使用。
- 1.2.11 起也會刪除這些介面在 `HKLM\...\NetworkList\Profiles` 與 `Signatures\Unmanaged` 留下的網路設定檔；只刪名稱與 `adapters.txt` 記錄完全相同、`Managed` 為 0、沒有子機碼，且 Windows 未回報為已連線的項目。
- 帳號會顯示在畫面上，也會出現在 OpenConnect 子程序的命令列。
- 伺服器 TLS 憑證驗證維持開啟，沒有略過驗證的選項。
- 內嵌套件的 SHA-256 只用來確認解開的檔案與建置時相同，不是數位簽章，也不是加密。
- 執行檔未經程式碼簽章；請以 Release 頁的 `SHA256SUMS` 核對下載的檔案。
