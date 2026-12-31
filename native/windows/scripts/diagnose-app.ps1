$events = Get-WinEvent -FilterHashtable @{
    LogName = 'Application'
    StartTime = (Get-Date).AddHours(-2)
} -ErrorAction SilentlyContinue
$events | Where-Object {
    $_.Message -match 'Zvukopis|zvuk_ffi|WindowsAppSDK'
} | Select-Object -First 8 | Format-List TimeCreated, Id, ProviderName, Message
