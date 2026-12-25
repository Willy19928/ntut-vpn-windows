# 驗收紀錄

## v1.2.12

- 曾經連上之後，若重新登入時連不到學校伺服器，改為持續重試最多 60 分鐘，不再用掉一般的 5 次失敗額度；短暫斷網不會讓程式停止。這種失敗發生在送出密碼之前。
- 記錄 VPN 介面的動作移到背景執行，不再拖慢路由設定的狀態更新與穩定計時。
- Release 檔案改由 GitHub Actions 測試並編譯。

## v1.2.11

- 換線後一併刪除 Windows 為已移除的 Wintun 介面留下的網路設定檔（`NetworkList\Profiles` 與 `Signatures\Unmanaged`），避免每次重連累積一筆。
- 重連時 Wintun 網卡建立失敗改用獨立的 10 次上限，不再用掉一般的 5 次失敗額度；首次連線建卡失敗仍立即停止。

## v1.2.10

- Windows 無法建立 Wintun 網卡（`Could not create Wintun adapter`）時，明確說明是網卡建立失敗；OpenConnect 隨後顯示的 `Cookie was rejected by server` 是連帶結果，不是帳密或登入問題。首次連線因此失敗時，建議稍後再試或重新開機。

## v1.2.9

- hook 與路由程式各寫一份事件記錄，不再互相覆蓋；短時間內連續發生的事件不會漏掉，路由完成與 OpenConnect 重連分開判斷。
- OpenConnect 自行重連 120 秒仍未完成時，結束 OpenConnect 重新登入，計為一次失敗。
- 同一連線出現 3 次 `Could not retrieve packet from Wintun adapter`（Wintun 介面停止運作）時，立即重新啟動 OpenConnect，計為一次失敗。
- 連線前先刪除先前留下、通往 VPN 伺服器的 /32（IPv6 為 /128）路由。
- IPv4／IPv6 預設閘道改取 metric 最低的預設路由，不再取第一列；判斷不依賴本地化文字。

## v1.2.8

- 連上之後因 cookie 失效被伺服器結束時，登出回報的 `Invalid user name` 不再被當成帳密錯誤而停止重連。
- 換線後刪除 Windows 為已移除的 Wintun 介面留下的空登錄機碼。
- 同一階段的狀態訊息只顯示一次，斷線清理耗時從第一次通知起算。
- 斷線清理收尾順序調整，避免漏印清理耗時。
- IPv4 刪除位址改用 `store=active`。
- 日誌不再把 `SSL session: The ...` 誤遮；JSON 格式的 `"token": "..."` 也會遮蔽。

## v1.2.7（2026-12-07）

長時間掛機搭配遠端桌面時的穩定性修正。

- **預設只走 HTTPS/TLS 通道**（`--no-dtls`）：GlobalProtect 在 tunnel-timeout 前 60 秒重新交換金鑰，ESP/UDP 通道此時曾中斷數分鐘、讓遠端桌面斷線；TLS 通道在同樣的重新交換下未中斷。`-UseEsp` 可改回 ESP。
- **重連規則**：曾連線成功後，暫時性錯誤（網路、TLS、建立介面、路由設定失敗）會重試，最多連續 5 次，間隔 5、10、20、30 秒；1.2.6 只要 4 小時換線時失敗一次就整個停止。第一次連線失敗、帳密被拒、憑證驗證失敗仍立即停止。
- **換線更快**：穩定連線結束後立即重新登入，不再固定等 5 秒；vpnc-script 只查詢預設路由那幾列，學校未下發 DNS、WINS、IPv6 時不再執行對應的清除與查詢，NTUT 連線時的外部指令由 10 個減為 5 個。
- **錯誤視窗不再自己關閉**：連線期間按過的鍵會留在主控台緩衝區，1.2.6 的錯誤暫停讀到殘留的 Enter 後立刻結束（實測 86 ms）。現在先清空緩衝，再要求按 Enter 或 Q；連線期間關閉主控台快速編輯模式，結束時還原。
- **時間戳與耗時**：訊息帶日期時間（OpenConnect 加上 `--timestamp`），顯示登入與建立介面、路由設定、斷線清理的耗時與通道中斷時間；重新交換金鑰後的重連會另外標示。
- **診斷紀錄**：`%LOCALAPPDATA%\NTUT-VPN\logs`，限制大小，`-NoLog` 可關閉；OpenConnect 輸出脫敏後才寫入，程式自己的狀態訊息只遮帳號（整字比對），介面名稱保留；內容見 SECURITY.md。
- **執行資料夾移出 `%TEMP%`**：改為 `%LOCALAPPDATA%\NTUT-VPN\runtime-<GUID>`，避免 Windows 自動清理暫存檔刪掉長時間執行中的腳本。執行期間持有 `runtime.lock`；啟動時清除超過 10 分鐘且未使用的殘留資料夾，也清除舊版留在 `%TEMP%` 的資料夾（其 OpenConnect 仍在執行時跳過）。
- 測試：`tests/Test-StateRace.ps1` 10 項通過；新增 `tests/Test-Supervisor.ps1` 34 項與 `tests/Test-RouteScript.ps1` 9 項通過。路由測試改用 1.2.6 的 vpnc-script 時有 3 項失敗。
- `NTUT-VPN.exe -SelfTest` 通過。

### 未涵蓋

- 未實際連線驗證：跨 4 小時換線的實際空窗秒數、遠端桌面是否不再於重新交換金鑰時斷線、TLS 通道長時間的傳輸表現。

## v1.2.6（2026-11-17）

修正自動重連偶爾失敗：伺服器斷線後重新連線時，清除上一輪狀態檔可能撞上檔案正被讀取而中斷，殘留的「取消」標記讓新連線跳過路由／DNS 設定，120 秒後結束程式。

- `hook.js` 清除狀態檔時遇到佔用會重試，單一檔案失敗不再中斷其餘清理。
- 標記檔（started／cancel／ready／cleanup／recovering）都帶本輪 token，上一輪殘留的不會被採信。
- 監控程式讀狀態檔時不阻擋刪除與改寫，每輪啟動前先清除上一輪的檔案；收到「已取消」狀態時會顯示訊息。
- `tests/Test-StateRace.ps1` 通過 10 項檢查；同一測試在 v1.2.5 原始碼上有 4 項失敗，重現了問題。
- `NTUT-VPN.exe -SelfTest` 通過。

## v1.2.5（2026-11-14）

EXE 加入圖示，釘選到開始功能表或工作列時不再顯示預設圖示。程式行為與 v1.2.4 相同，PS1 位元組未變。

- `NTUT-VPN.ico` 的 16 至 256 px 共 8 種尺寸皆已嵌入 EXE。
- `NTUT-VPN.exe -SelfTest` 通過。

## v1.2.4（2026-11-04）

第一個公開版本。

- `scripts/build.ps1` 從原始碼建置 `NTUT-VPN.ps1` 與 `NTUT-VPN.exe`；同一份原始碼重複建置，PS1 雜湊相同。
- `NTUT-VPN.exe -SelfTest` 通過：內嵌套件雜湊、解壓縮、DLL 載入、OpenConnect v9.21 與 gp 協定、Wintun 簽章、監控程式編譯。
- 失敗時保留視窗：觸發錯誤後視窗等待 Enter，再以非零代碼結束。
- 路由設定：以超過 10 秒的模擬設定測試回呼與背景 worker 的分工、序列化與清理；既有路由核對以 9 組案例測試。
- 每次使用不同名稱的 Wintun 介面：以系統管理員權限實際建立、開啟、啟動並釋放隨機名稱的介面，未留下測試介面。
- 以發佈的 `NTUT-VPN.exe` 實際登入學校 VPN，連線成功並可正常使用。

### 未涵蓋

- 未測試長時間自然中斷後的重連、休眠喚醒與 Wi-Fi 切換。
