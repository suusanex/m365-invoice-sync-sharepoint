# m365-invoice-sync-sharepoint

複数の課金画面から請求書を一つずつ回収する代わりに、Azure Automation から指定した SharePoint ライブラリ直下へ PDF を集約します。**対象口座の Microsoft 365・Azure を区別しません。** 元の契約ごとの閲覧権限はコピーされません。全請求書を共有できる専用サイトを用意できない場合は、元の管理画面を使ってください。

現状は実機検証前です。[課金口座一覧](https://learn.microsoft.com/rest/api/billing/billing-accounts/list?view=rest-billing-2024-04-01) → [期間内の一覧](https://learn.microsoft.com/rest/api/billing/invoices/list-by-billing-account?view=rest-billing-2024-04-01) → [各請求書の既定 PDF](https://learn.microsoft.com/rest/api/billing/invoices/download-by-billing-account?view=rest-billing-2024-04-01) を使います。付属の税領収書や明細 ZIP は対象外です。

- 個別取得を試す契約は MCA・MPA・EA。M365 単独契約での可視性や、各契約での実行 ID の権限は未確認です。
- MOSA は対応未確認で、Azure の MOSP と同一視しません。その他・不明な契約は一覧まで試し、保存せず失敗を報告します。API に現れない契約は管理画面で確認し、未取得分は手動で補ってください。
- 公開クラウド用。Azure Automation の標準ランタイムで直接実行するため、Runbook とその試験は PowerShell 7.4 以上と .NET 標準機能を使います。ローカル試験は別プロセスで `pwsh -NoProfile -File ./Test-Invoices.ps1`。合成データのみでクラウド接続なし。

## 1. 管理者の読み取り調査

独立テストテナントで開始します。Azure CLI と PowerShell を使用。値は手元だけで置換し、ジョブ出力・識別子・API 応答・PDF は公開しないでください。ジョブ閲覧者と Runbook 編集者も制限してください。

```powershell
az login --tenant <tenant-id> --allow-no-subscriptions
az account show --query tenantId
./Sync-Invoices.ps1 -LocalAdmin $true -Mode Probe -StartDate 2026-01-01 -EndDate 2026-01-31
```

日付は請求対象期間の API 条件で、発行日フィルターではありません。両方省略時は UTC 前月。請求書のある期間に変更してください。管理者だけが includeAll=true を使用します。対応する Entra 管理者ロールが必要で、列挙できても PDF 権限があるとは限りません。Probe は取得 URL 発行と PDF 先頭の確認までで、保存しません。

管理センター・Azure の課金画面と、口座名（Account の API name）、契約、請求書番号、件数を非公開で突合します。空一覧は取得実証になりません。口座なしの場合は失敗しますが、以下の Smoke は独立して試せます。

## 2. テスト環境へ導入

同じテナントの独立 Azure サブスクリプション、専用の新規リソースグループ、リソース作成権限が必要です。Microsoft.Automation を登録し、利用可能なリージョンを選びます。利用料に注意。既存アカウントへの適用は ID や認証設定を変えるため禁止です。

```powershell
az account set --subscription <test-subscription-id>
az account show --query "{tenant:tenantId,subscription:id}"
az group create -n <new-group> -l <region>
az deployment group what-if -g <new-group> -f main.bicep -p accountName=<new-name>
# 追加だけであることを確認してから実行
az deployment group create -g <new-group> -f main.bicep -p accountName=<new-name> --query properties.outputs.principalId.value -o tsv
```

Azure Portal → 作成した Automation アカウント → ID でシステム割り当てのオブジェクト ID が出力と一致することを確認。ランタイム環境で PowerShell 7.4 を作成し、Runbook → インポート → ファイルから Sync-Invoices.ps1 を選択、種類 PowerShell、上記環境を関連付けて作成 → 編集 → 公開。[ランタイム環境](https://learn.microsoft.com/azure/automation/manage-runtime-environment) と [ID](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation) を参照。追加モジュール・保存シークレットは不要です。更新時は同じ Runbook の下書きを固定コミットの内容で置換、テスト後に公開します。

### 課金権限と ID の比較

課金口座所有者が Azure Portal → コストの管理と請求 → 課金スコープ → 各対象 MCA 口座 → アクセス制御で [課金アカウント閲覧者](https://learn.microsoft.com/azure/cost-management-billing/manage/understand-mca-roles) に上記 ID を追加し、割り当てを確認します。サブスクリプションの閲覧者とは別です。ID を選べない場合や EA・MPA では、[契約別権限](https://learn.microsoft.com/azure/cost-management-billing/automate/cost-management-api-permissions) を管理者と確認し、付与できない場合は未対応として記録します。管理者資格情報で代用しません。

公開 Runbook → 開始 → Mode=Probe、LocalAdmin=false、同じ日付、Accounts 空欄。管理者の結果と比較し、差異は権限・契約・期間を確認します。新しい口座は ID に見えない可能性があるので、契約追加時と定期的に手順1も再実行します。

### SharePoint 権限

[アプリロール付与](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/assign-app-role-managed-identity-powershell) と [サイト許可](https://learn.microsoft.com/graph/api/site-post-permissions) は管理者が一度だけ実施します。例は Microsoft.Graph.Authentication 導入済みの PowerShell と、必要な同意・権限を持つ特権ロール管理者およびサイト管理者向けです。広い権限は設定用セッションだけで、実行 ID には Sites.Selected と専用サイトの write のみを与えます。サイト内の他のライブラリもアクセス可能です。

```powershell
Connect-MgGraph -TenantId '<tenant-id>' -ContextScope Process -Scopes Application.Read.All,AppRoleAssignment.ReadWrite.All,Sites.FullControl.All
$g='https://graph.microsoft.com/v1.0'
$id='<principalId>'
$mi=Invoke-MgGraphRequest GET "$g/servicePrincipals/$id"
$api=(Invoke-MgGraphRequest GET "$g/servicePrincipals?%24filter=appId%20eq%20'00000003-0000-0000-c000-000000000000'").value[0]
$role=$api.appRoles | Where-Object { $_.value -eq 'Sites.Selected' -and $_.allowedMemberTypes -contains 'Application' }
$site=(Invoke-MgGraphRequest GET "$g/sites/<host>.sharepoint.com:/sites/<site-path>").id
$mi.displayName; $mi.appId; $site
(Invoke-MgGraphRequest GET "$g/sites/$site/drives").value | Select-Object name,id,webUrl
(Invoke-MgGraphRequest GET "$g/servicePrincipals/$id/appRoleAssignments").value
(Invoke-MgGraphRequest GET "$g/sites/$site/permissions").value
```

対象テナント・実行 ID・サイト URL を照合し、保存先の drive の id を控えます。各一覧の次ページがあれば確認し、以下は未付与の行だけ実行します。既存の許可は削除・上書きしません。

```powershell
Invoke-MgGraphRequest POST "$g/servicePrincipals/$id/appRoleAssignments" -Body (@{principalId=$id;resourceId=$api.id;appRoleId=$role.id} | ConvertTo-Json) -ContentType application/json
$grant=@{roles=@('write'); grantedToIdentities=@(@{application=@{id=$mi.appId;displayName=$mi.displayName}})}
Invoke-MgGraphRequest POST "$g/sites/$site/permissions" -Body ($grant | ConvertTo-Json -Depth 6) -ContentType application/json
Disconnect-MgGraph
```

## 3. 保存確認と運用

1. 権限反映後、開始 → Mode=Smoke、DriveId=控えた値。請求 API は呼びません。ライブラリ直下で invoice-smoke.pdf が空白1ページとして開けること、再実行で Created → Unchanged、別サイトの未許可 drive では拒否されることを確認します（負の試験はテスト環境のみ）。
2. Mode=Sync、同じ DriveId、Accounts=照合済みの全対象口座名を半角カンマ区切り、StartDate・EndDate=調査期間、LocalAdmin=false。口座と請求書名から SHA-256 で決まるファイル名をジョブ出力と照合し、PDF の内容と件数を確認します。再実行で同一内容はスキップし、異なる内容は Conflict として上書きしません。並行起動は避けてください。
3. Missing は想定口座が見えない状態、Unexpected は未指定で保存しない口座です。403 は該当段階の権限、404 は文書や保存先、429 は呼出頻度を確認します。失敗は他の取得可能な口座・請求書を処理してからジョブ失敗になります。口座列挙自体の失敗は停止します。原因解消後に同じ期間で再実行してください。Processed は既存一致を含み、全件保証ではありません。
4. 実請求書がない場合は Probe の取得・Sync を未検証のまま残し、導入先管理者が同じコミットで手順1から再確認します。公開報告は契約種別ごとの各段階の成否・匿名化した件数と失敗分類だけにします。
5. 必要になったら同じ Runbook → スケジュール → 月次をリンクし、日付を空欄にして前月分を取得します。発行遅延分は期間指定で再実行します。停止時はリンク解除、撤去時は付与したサイト許可・アプリロール・課金ロールを解除してから専用リソースを削除します。保存済み PDF は別管理です。
