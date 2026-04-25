param(
    [switch]$SelfTest
)

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

$script:AppName = "Focus Guard"
$script:RootDir = Split-Path -Parent $PSCommandPath
$script:ConfigPath = Join-Path $script:RootDir "focus_guard_config.json"
$script:HostsBegin = "# BEGIN FOCUS_GUARD"
$script:HostsEnd = "# END FOCUS_GUARD"
$script:SafeRedirectUrl = "https://aluno.gamaprevest.com/"
$script:FocusActive = $false
$script:FocusEnd = $null
$script:LastSave = Get-Date
$script:Pulse = $false
$script:Config = $null
$script:Controls = @{}
$script:CurrentTab = "Sites"
$script:ManualSiteBlock = $true

$script:DayLabels = @("Seg", "Ter", "Qua", "Qui", "Sex", "Sab", "Dom")
$script:ModeLabels = @{
    focus = "So no foco"
    always = "Sempre bloqueado"
}
$script:LabelModes = @{
    "So no foco" = "focus"
    "Sempre bloqueado" = "always"
}

if (-not ("FocusGuardWin32" -as [type])) {
    Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class FocusGuardWin32 {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
}
"@
}

function ConvertTo-Hashtable {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        $result = @{}
        foreach ($key in $Value.Keys) {
            $result[$key] = ConvertTo-Hashtable $Value[$key]
        }
        return $result
    }
    if ($Value -is [pscustomobject]) {
        $result = @{}
        foreach ($property in $Value.PSObject.Properties) {
            $result[$property.Name] = ConvertTo-Hashtable $property.Value
        }
        return $result
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $items = @()
        foreach ($item in $Value) {
            $items += ,(ConvertTo-Hashtable $item)
        }
        return $items
    }
    return $Value
}

function Normalize-AppName {
    param([string]$Value)
    $name = ($Value -replace "/", "\").Trim().Trim('"').Trim("'")
    if (-not $name) { return $null }
    $name = Split-Path -Leaf $name
    $name = $name.ToLowerInvariant()
    if (-not $name.Contains(".")) { $name = "$name.exe" }
    return $name
}

function Normalize-Site {
    param([string]$Value)
    $text = ($Value + "").Trim().ToLowerInvariant()
    if (-not $text) { return $null }
    try {
        if ($text.Contains("://")) {
            $uri = [Uri]$text
            $text = $uri.Host
        } else {
            $text = ($text -split "/|\?|\#")[0]
            if ($text.Contains(":")) { $text = ($text -split ":")[0] }
        }
    } catch {}
    $text = $text.Trim(".")
    if ($text.StartsWith("*.")) { $text = $text.Substring(2) }
    if (-not $text -or $text -match "\s") { return $null }
    return $text
}

function Normalize-Days {
    param($Values)
    $days = New-Object System.Collections.Generic.List[int]
    foreach ($value in @($Values)) {
        $day = 0
        if ([int]::TryParse(($value + ""), [ref]$day) -and $day -ge 0 -and $day -le 6 -and -not $days.Contains($day)) {
            $days.Add($day)
        }
    }
    return @($days | Sort-Object)
}

function Normalize-Dates {
    param($Values)
    $dates = New-Object System.Collections.Generic.List[string]
    foreach ($value in @($Values)) {
        $text = ($value + "").Trim()
        if (-not $text) { continue }
        $parsed = [DateTime]::MinValue
        if ([DateTime]::TryParseExact($text, "yyyy-MM-dd", $null, [Globalization.DateTimeStyles]::None, [ref]$parsed) -or
            [DateTime]::TryParseExact($text, "dd/MM/yyyy", $null, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            $iso = $parsed.ToString("yyyy-MM-dd")
            if (-not $dates.Contains($iso)) { $dates.Add($iso) }
        }
    }
    return @($dates | Sort-Object)
}

function Split-DateText {
    param([string]$Text)
    return @(($Text + "").Replace(";", ",").Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function New-Rule {
    param(
        [string]$Name,
        [string]$Mode = "focus",
        $AllowedDays = @(),
        $AllowedDates = @()
    )
    if ($Mode -ne "always") { $Mode = "focus" }
    return @{
        name = $Name
        mode = $Mode
        allowed_days = @(Normalize-Days $AllowedDays)
        allowed_dates = @(Normalize-Dates $AllowedDates)
    }
}

function Normalize-RuleList {
    param($Values, [switch]$IsSite)
    $rules = @{}
    foreach ($value in @($Values)) {
        if ($value -is [string]) {
            $name = if ($IsSite) { Normalize-Site $value } else { Normalize-AppName $value }
            if ($name) { $rules[$name] = New-Rule -Name $name }
            continue
        }
        if ($value -is [System.Collections.IDictionary]) {
            $raw = $value["name"]
            $name = if ($IsSite) { Normalize-Site $raw } else { Normalize-AppName $raw }
            if ($name) {
                $rules[$name] = New-Rule -Name $name -Mode ($value["mode"] + "") -AllowedDays $value["allowed_days"] -AllowedDates $value["allowed_dates"]
            }
        }
    }
    return @($rules.Values | Sort-Object name)
}

function Load-Config {
    $default = @{
        sites = @()
        apps = @()
        usage = @{ apps = @{}; windows = @{}; sites = @{} }
        session_minutes = 25
        password = @{ salt = ""; hash = "" }
        theme = "light"
        theme_prompted = $false
    }
    if (Test-Path $script:ConfigPath) {
        try {
            $loaded = ConvertTo-Hashtable (Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json)
            foreach ($key in $default.Keys) {
                if (-not $loaded.ContainsKey($key)) { $loaded[$key] = $default[$key] }
            }
            if (-not $loaded["usage"]) { $loaded["usage"] = @{ apps = @{}; windows = @{} } }
            if (-not $loaded["usage"].ContainsKey("apps")) { $loaded["usage"]["apps"] = @{} }
            if (-not $loaded["usage"].ContainsKey("windows")) { $loaded["usage"]["windows"] = @{} }
            if (-not $loaded["usage"].ContainsKey("sites")) { $loaded["usage"]["sites"] = @{} }
            if (-not $loaded["password"]) { $loaded["password"] = @{ salt = ""; hash = "" } }
            if (-not $loaded["password"].ContainsKey("salt")) { $loaded["password"]["salt"] = "" }
            if (-not $loaded["password"].ContainsKey("hash")) { $loaded["password"]["hash"] = "" }
            $loaded["sites"] = @(Normalize-RuleList $loaded["sites"] -IsSite)
            $loaded["apps"] = @(Normalize-RuleList $loaded["apps"])
            return $loaded
        } catch {
            return $default
        }
    }
    return $default
}

function Save-Config {
    $json = $script:Config | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($script:ConfigPath, $json, [Text.UTF8Encoding]::new($false))
}

function Get-ThemePalette {
    param([string]$Theme)
    if ($Theme -eq "dark") {
        return @{
            Window = "#0F172A"
            Surface = "#111C2E"
            Panel = "#172338"
            PanelAlt = "#1E2B42"
            Border = "#314156"
            Text = "#EAF2FB"
            Muted = "#9FB0C3"
            Timer = "#08111F"
            ChipOff = "#26364A"
            TabIdle = "#172338"
            TabActive = "#243449"
            TabActiveText = "#EAF2FB"
            ButtonNeutral = "#243449"
            List = "#101B2D"
            Badge = "#26364A"
            BadgeText = "#EAF2FB"
        }
    }
    return @{
        Window = "#DFE9F3"
        Surface = "#DFE9F3"
        Panel = "#F2F6FA"
        PanelAlt = "#FFFFFF"
        Border = "#C4D4E3"
        Text = "#102033"
        Muted = "#526170"
        Timer = "#102033"
        ChipOff = "#E2E8F0"
        TabIdle = "#F2F6FA"
        TabActive = "#102033"
        TabActiveText = "#FFFFFF"
        ButtonNeutral = "#E8EEF5"
        List = "#FFFFFF"
        Badge = "#D8EAFE"
        BadgeText = "#102033"
    }
}

function Brush {
    param([string]$Color)
    return [Windows.Media.BrushConverter]::new().ConvertFromString($Color)
}

function Get-PasswordHash {
    param([string]$Password, [string]$Salt)
    $sha = [Security.Cryptography.SHA256]::Create()
    $bytes = [Text.Encoding]::UTF8.GetBytes("$Salt`:$Password")
    return [Convert]::ToBase64String($sha.ComputeHash($bytes))
}

function Show-PasswordDialog {
    param(
        [string]$Title,
        [string]$Prompt,
        [switch]$Confirm
    )
    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize"
        SizeToContent="WidthAndHeight"
        Background="Transparent"
        AllowsTransparency="True"
        WindowStyle="None">
  <Border Background="#F2F6FA" CornerRadius="18" Padding="22" BorderBrush="#C4D4E3" BorderThickness="1">
    <StackPanel Width="340">
      <TextBlock x:Name="TitleText" FontFamily="Segoe UI" FontSize="18" FontWeight="SemiBold" Foreground="#102033" Margin="0,0,0,8"/>
      <TextBlock x:Name="PromptText" FontFamily="Segoe UI" Foreground="#526170" TextWrapping="Wrap" Margin="0,0,0,14"/>
      <PasswordBox x:Name="PasswordBox" Height="34" Margin="0,0,0,10"/>
      <PasswordBox x:Name="ConfirmBox" Height="34" Margin="0,0,0,10"/>
      <TextBlock x:Name="ErrorText" Foreground="#D45745" FontSize="12" Margin="0,0,0,10"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
        <Button x:Name="CancelButton" Content="Cancelar" Width="92" Height="34" Margin="0,0,8,0"/>
        <Button x:Name="OkButton" Content="OK" Width="92" Height="34" Background="#10B981" Foreground="White"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
"@
    [xml]$xml = $xaml
    $window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xml))
    $window.Owner = $script:MainWindow
    $window.FindName("TitleText").Text = $Title
    $window.FindName("PromptText").Text = $Prompt
    $window.FindName("ConfirmBox").Visibility = if ($Confirm) { "Visible" } else { "Collapsed" }
    $passwordBox = $window.FindName("PasswordBox")
    $confirmBox = $window.FindName("ConfirmBox")
    $errorText = $window.FindName("ErrorText")
    $script:DialogPassword = $null
    $window.FindName("CancelButton").Add_Click({ $window.DialogResult = $false })
    $window.FindName("OkButton").Add_Click({
        if (-not $passwordBox.Password) {
            $errorText.Text = "Digite uma senha."
            return
        }
        if ($Confirm -and $passwordBox.Password -ne $confirmBox.Password) {
            $errorText.Text = "As senhas nao conferem."
            return
        }
        $script:DialogPassword = $passwordBox.Password
        $window.DialogResult = $true
    })
    $null = $passwordBox.Focus()
    if ($window.ShowDialog()) { return $script:DialogPassword }
    return $null
}

function Ensure-AppPassword {
    if (-not $script:Config["password"]["hash"]) {
        $newPassword = Show-PasswordDialog -Title "Criar senha do app" -Prompt "Crie uma senha para alterar regras permanentes." -Confirm
        if (-not $newPassword) { return $false }
        $saltBytes = New-Object byte[] 16
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($saltBytes)
        $salt = [Convert]::ToBase64String($saltBytes)
        $script:Config["password"]["salt"] = $salt
        $script:Config["password"]["hash"] = Get-PasswordHash -Password $newPassword -Salt $salt
        Save-Config
        return $true
    }
    $password = Show-PasswordDialog -Title "Senha do app" -Prompt "Digite a senha para alterar regras permanentes."
    if (-not $password) { return $false }
    $expected = $script:Config["password"]["hash"]
    $actual = Get-PasswordHash -Password $password -Salt $script:Config["password"]["salt"]
    return $actual -eq $expected
}

function Set-NewPassword {
    if ($script:Config["password"]["hash"]) {
        if (-not (Ensure-AppPassword)) {
            Set-Status "Senha incorreta."
            return
        }
    }
    $password = Show-PasswordDialog -Title "Definir senha" -Prompt "Nova senha para regras permanentes." -Confirm
    if (-not $password) { return }
    $saltBytes = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($saltBytes)
    $salt = [Convert]::ToBase64String($saltBytes)
    $script:Config["password"]["salt"] = $salt
    $script:Config["password"]["hash"] = Get-PasswordHash -Password $password -Salt $salt
    Save-Config
    Set-Status "Senha do app atualizada."
}

function Rule-IsBlockedNow {
    param($Rule)
    if ($Rule["mode"] -eq "always") {
        $now = Get-Date
        $today = $now.ToString("yyyy-MM-dd")
        if (@($Rule["allowed_dates"]) -contains $today) { return $false }
        $dayIndex = ((([int]$now.DayOfWeek) + 6) % 7)
        return -not (@($Rule["allowed_days"]) -contains $dayIndex)
    }
    return $script:FocusActive
}

function Get-BlockedAppsNow {
    return @($script:Config["apps"] | Where-Object { Rule-IsBlockedNow $_ } | ForEach-Object { $_["name"] })
}

function Get-BlockedSitesNow {
    return @($script:Config["sites"] | Where-Object { Rule-IsBlockedNow $_ } | ForEach-Object { $_["name"] })
}

function Get-ConfiguredSites {
    return @($script:Config["sites"] | ForEach-Object { $_["name"] })
}

function Get-ForbiddenSitesNow {
    $sites = @()
    foreach ($rule in @($script:Config["sites"])) {
        if ($rule["mode"] -eq "always") {
            if (Rule-IsBlockedNow $rule) { $sites += $rule["name"] }
        } else {
            if ($script:FocusActive -or $script:ManualSiteBlock) { $sites += $rule["name"] }
        }
    }
    return @($sites | Where-Object { $_ } | Sort-Object -Unique)
}

function Test-IsWindowsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]$identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Restart-AsWindowsAdmin {
    Start-Process powershell.exe -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"") -Verb RunAs
}

function Expand-Sites {
    param($Sites)
    $set = @{}
    foreach ($site in @($Sites)) {
        $domain = Normalize-Site $site
        if (-not $domain) { continue }
        $set[$domain] = $true
        if ($domain.StartsWith("www.")) { $set[$domain.Substring(4)] = $true } else { $set["www.$domain"] = $true }
    }
    return @($set.Keys | Sort-Object)
}

function Get-HostFromUrlText {
    param([string]$Value)
    $text = ($Value + "").Trim()
    if (-not $text) { return $null }
    try {
        if ($text -notmatch "^[a-zA-Z][a-zA-Z0-9+.-]*://") {
            $text = "https://$text"
        }
        $uri = [Uri]$text
        if ($uri.Host) { return $uri.Host.ToLowerInvariant().Trim(".") }
    } catch {}
    return $null
}

function Test-LooksLikeUrl {
    param([string]$Value)
    $text = ($Value + "").Trim()
    if (-not $text -or $text.Length -gt 500) { return $false }
    return $text -match "^(https?://)?([a-z0-9-]+\.)+[a-z]{2,}(:\d+)?(/|$)"
}

function Get-BrowserUrlFromHandle {
    param([IntPtr]$Hwnd, [string]$Exe)
    if (@("chrome.exe","msedge.exe","firefox.exe","brave.exe","opera.exe") -notcontains $Exe) { return "" }
    try {
        $root = [System.Windows.Automation.AutomationElement]::FromHandle($Hwnd)
        if (-not $root) { return "" }
        $condition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Edit
        )
        $edits = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
        foreach ($edit in $edits) {
            try {
                $pattern = $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                $value = ($pattern.Current.Value + "").Trim()
                if (Test-LooksLikeUrl $value) { return $value }
            } catch {}
            try {
                $value = ($edit.Current.Name + "").Trim()
                if (Test-LooksLikeUrl $value) { return $value }
            } catch {}
        }
    } catch {}
    return ""
}

function Get-BrowserAddressElement {
    param([IntPtr]$Hwnd, [string]$Exe)
    if (@("chrome.exe","msedge.exe","firefox.exe","brave.exe","opera.exe") -notcontains $Exe) { return $null }
    try {
        $root = [System.Windows.Automation.AutomationElement]::FromHandle($Hwnd)
        if (-not $root) { return $null }
        $condition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Edit
        )
        $edits = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
        foreach ($edit in $edits) {
            try {
                $pattern = $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                $value = ($pattern.Current.Value + "").Trim()
                if (Test-LooksLikeUrl $value) { return $edit }
            } catch {}
        }
        if ($edits.Count -gt 0) { return $edits[0] }
    } catch {}
    return $null
}

function Test-SiteMatchesBrowser {
    param($Info, $Sites)
    if (-not $Info -or @("chrome.exe","msedge.exe","firefox.exe","brave.exe","opera.exe") -notcontains $Info.exe) {
        return $null
    }
    $domains = @(Expand-Sites $Sites)
    if ($domains.Count -eq 0) { return $null }

    $host = Get-HostFromUrlText $Info.url
    if ($host) {
        foreach ($domain in $domains) {
            if ($host -eq $domain -or $host.EndsWith(".$domain")) { return $domain }
        }
    }

    $title = ($Info.title + "").ToLowerInvariant()
    foreach ($domain in $domains) {
        $label = (($domain -replace "^www\.", "") -split "\.")[0]
        if ($label -and $title.Contains($label.ToLowerInvariant())) { return $domain }
    }
    return $null
}

function Redirect-BrowserToSafeSite {
    param($Info, [string]$MatchedSite)
    if (-not $Info -or -not $Info.hwnd) { return $false }
    try {
        [FocusGuardWin32]::SetForegroundWindow([IntPtr]$Info.hwnd) | Out-Null
        Start-Sleep -Milliseconds 80
        $address = Get-BrowserAddressElement -Hwnd ([IntPtr]$Info.hwnd) -Exe $Info.exe
        if ($address) {
            try {
                $address.SetFocus()
                $pattern = $address.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                $pattern.SetValue($script:SafeRedirectUrl)
                [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
                Set-Status "Site proibido redirecionado para o portal."
                return $true
            } catch {}
        }

        [System.Windows.Forms.SendKeys]::SendWait("^l")
        Start-Sleep -Milliseconds 40
        [System.Windows.Forms.SendKeys]::SendWait($script:SafeRedirectUrl)
        [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
        Set-Status "Site proibido redirecionado para o portal."
        return $true
    } catch {
        Set-Status "Detectei $MatchedSite, mas nao consegui redirecionar."
        return $false
    }
}

function Set-HostsBlocks {
    param($Sites)
    if (-not (Test-IsWindowsAdmin)) {
        Set-Status "Sites salvos. Para bloqueio forte de sites, use Windows admin."
        return
    }
    try {
        $hostsPath = Join-Path $env:SystemRoot "System32\drivers\etc\hosts"
        $text = [IO.File]::ReadAllText($hostsPath)
        $pattern = "(?s)\r?\n?# BEGIN FOCUS_GUARD.*?# END FOCUS_GUARD\r?\n?"
        $clean = [regex]::Replace($text, $pattern, "`r`n").TrimEnd() + "`r`n"
        $domains = Expand-Sites $Sites
        if ($domains.Count -gt 0) {
            $lines = $domains | ForEach-Object { "0.0.0.0 $_" }
            $clean += "`r`n$script:HostsBegin`r`n" + ($lines -join "`r`n") + "`r`n$script:HostsEnd`r`n"
        }
        $backup = Join-Path (Split-Path $hostsPath) ("hosts.focus_guard_backup_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
        try { [IO.File]::WriteAllText($backup, $text) } catch {}
        [IO.File]::WriteAllText($hostsPath, $clean)
        ipconfig /flushdns | Out-Null
        Set-Status "Bloqueio forte de sites atualizado."
    } catch {
        Set-Status "Falha ao aplicar sites: $($_.Exception.Message)"
    }
}

function Get-ActiveWindowInfo {
    $hwnd = [FocusGuardWin32]::GetForegroundWindow()
    if ($hwnd -eq [IntPtr]::Zero) { return $null }
    $builder = New-Object Text.StringBuilder 1024
    $null = [FocusGuardWin32]::GetWindowText($hwnd, $builder, $builder.Capacity)
    [uint32]$pid = 0
    $null = [FocusGuardWin32]::GetWindowThreadProcessId($hwnd, [ref]$pid)
    try {
        $process = Get-Process -Id $pid -ErrorAction Stop
        return @{
            title = $builder.ToString()
            exe = ($process.ProcessName.ToLowerInvariant() + ".exe")
            pid = [int]$pid
            hwnd = $hwnd
            url = Get-BrowserUrlFromHandle -Hwnd $hwnd -Exe ($process.ProcessName.ToLowerInvariant() + ".exe")
        }
    } catch {
        return $null
    }
}

function Format-Time {
    param([double]$Seconds)
    $span = [TimeSpan]::FromSeconds([Math]::Max(0, [int]$Seconds))
    if ($span.Hours -gt 0) { return "{0}:{1:00}:{2:00}" -f $span.Hours, $span.Minutes, $span.Seconds }
    return "{0:00}:{1:00}" -f $span.Minutes, $span.Seconds
}

function Format-Days {
    param($Days)
    $days = @(Normalize-Days $Days)
    if ($days.Count -eq 0) { return "Nenhum" }
    if ($days.Count -eq 7) { return "Todos" }
    return (($days | ForEach-Object { $script:DayLabels[$_] }) -join ", ")
}

function Format-Dates {
    param($Dates)
    $dates = @(Normalize-Dates $Dates)
    if ($dates.Count -eq 0) { return "Nenhuma" }
    return $dates -join ", "
}

function Set-Status {
    param([string]$Message)
    if ($script:Controls.StatusText) { $script:Controls.StatusText.Text = $Message }
}

function Get-VisualDescendants {
    param($Root)
    $items = @()
    if (-not $Root) { return $items }
    $count = [Windows.Media.VisualTreeHelper]::GetChildrenCount($Root)
    for ($i = 0; $i -lt $count; $i++) {
        $child = [Windows.Media.VisualTreeHelper]::GetChild($Root, $i)
        $items += $child
        $items += Get-VisualDescendants $child
    }
    return $items
}

function Set-ControlTextColor {
    param($Control, [string]$Color)
    if (-not $Control) { return }
    $brush = Brush $Color
    if ($Control.PSObject.Properties.Name -contains "Foreground") {
        $Control.Foreground = $brush
    }
    foreach ($child in Get-VisualDescendants $Control) {
        if ($child -is [Windows.Controls.TextBlock]) {
            $child.Foreground = $brush
        }
        if ($child.PSObject.Properties.Name -contains "Foreground") {
            try { $child.Foreground = $brush } catch {}
        }
    }
}

function Update-ThemeSwitch {
    param([switch]$Animate)
    if (-not $script:Controls.ThemeSwitchTrack) { return }
    $isDark = $script:Config["theme"] -eq "dark"
    $script:Controls.ThemeSwitchTrack.Background = Brush $(if ($isDark) { "#334155" } else { "#FBBF24" })
    $to = if ($isDark) { [Windows.Thickness]::new(4, 0, 0, 0) } else { [Windows.Thickness]::new(32, 0, 0, 0) }
    if ($Animate) {
        $animation = New-Object Windows.Media.Animation.ThicknessAnimation
        $animation.To = $to
        $animation.Duration = [Windows.Duration]::new([TimeSpan]::FromMilliseconds(180))
        $animation.EasingFunction = New-Object Windows.Media.Animation.CubicEase -Property @{ EasingMode = "EaseOut" }
        $script:Controls.ThemeSwitchKnob.BeginAnimation([Windows.FrameworkElement]::MarginProperty, $animation)
    } else {
        $script:Controls.ThemeSwitchKnob.Margin = $to
    }
}

function Apply-Theme {
    param([switch]$AnimateSwitch)
    if (-not $script:MainWindow) { return }
    $palette = Get-ThemePalette $script:Config["theme"]
    $script:MainWindow.Background = Brush $palette.Window
    foreach ($name in @("RootGrid")) {
        if ($script:Controls[$name]) { $script:Controls[$name].Background = Brush $palette.Surface }
    }
    foreach ($name in @("HeaderCard","SitesPanel","AppsPanel","TempoPanel","ManualPanel")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush $palette.Panel
            $script:Controls[$name].BorderBrush = Brush $palette.Border
        }
    }
    if ($script:Controls.TimerCard) { $script:Controls.TimerCard.Background = Brush $palette.Timer }
    foreach ($name in @("SiteList","AppList")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush $palette.List
            $script:Controls[$name].BorderBrush = Brush $palette.Border
            $script:Controls[$name].Foreground = Brush $palette.Text
        }
    }
    foreach ($name in @("AdminButton","PasswordButton","RemoveSiteButton","RemoveAppButton","ApplySitesButton","RefreshUsageButton")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush $palette.ButtonNeutral
            Set-ControlTextColor $script:Controls[$name] $palette.Text
        }
    }
    foreach ($name in @("StartButton","SaveSiteButton","SaveAppButton")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush "#10B981"
            Set-ControlTextColor $script:Controls[$name] "#FFFFFF"
        }
    }
    foreach ($name in @("StopButton","ResetUsageButton")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush "#D96A5F"
            Set-ControlTextColor $script:Controls[$name] "#FFFFFF"
        }
    }
    foreach ($name in @("StatusText")) {
        if ($script:Controls[$name]) { $script:Controls[$name].Foreground = Brush $palette.Muted }
    }
    foreach ($element in Get-VisualDescendants $script:MainWindow) {
        if ($element -is [Windows.Controls.TextBlock]) {
            $element.Foreground = Brush $palette.Text
        }
        if ($element -is [Windows.Controls.TextBox]) {
            $element.Background = Brush $palette.PanelAlt
            $element.Foreground = Brush $palette.Text
            $element.BorderBrush = Brush $palette.Border
        }
        if ($element -is [Windows.Controls.ComboBox]) {
            $element.Background = Brush $palette.PanelAlt
            $element.Foreground = Brush $palette.Text
            $element.BorderBrush = Brush $palette.Border
        }
    }
    $script:Controls.TimerText.Foreground = Brush "#F8FAFC"
    if ($script:Controls.SessionLabel) { $script:Controls.SessionLabel.Foreground = Brush "#93C5FD" }
    if ($script:Controls.MinutesLabel) { $script:Controls.MinutesLabel.Foreground = Brush "#CBD5E1" }
    $script:Controls.StatusText.Foreground = Brush $palette.Muted
    $script:Controls.FocusChipText.Foreground = Brush $(if ($script:FocusActive) { "#FFFFFF" } else { $palette.Text })
    foreach ($name in @("AdminButton","PasswordButton","RemoveSiteButton","RemoveAppButton","ApplySitesButton","RefreshUsageButton")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush $palette.ButtonNeutral
            Set-ControlTextColor $script:Controls[$name] $palette.Text
        }
    }
    foreach ($name in @("StartButton","SaveSiteButton","SaveAppButton")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush "#10B981"
            Set-ControlTextColor $script:Controls[$name] "#FFFFFF"
        }
    }
    foreach ($name in @("StopButton","ResetUsageButton")) {
        if ($script:Controls[$name]) {
            $script:Controls[$name].Background = Brush "#D96A5F"
            Set-ControlTextColor $script:Controls[$name] "#FFFFFF"
        }
    }
    Set-Tab $script:CurrentTab
    Apply-DayButtonTheme "Site"
    Apply-DayButtonTheme "App"
    Update-TimerUi
    Update-ThemeSwitch -Animate:$AnimateSwitch
    Refresh-Usage
}

function Toggle-Theme {
    $script:Config["theme"] = if ($script:Config["theme"] -eq "dark") { "light" } else { "dark" }
    $script:Config["theme_prompted"] = $true
    Save-Config
    Apply-Theme -AnimateSwitch
    $label = if ($script:Config["theme"] -eq "dark") { "modo escuro" } else { "modo claro" }
    Set-Status "Tema alterado para $label."
}

function Prompt-ThemeChoice {
    if ($script:Config["theme_prompted"]) { return }
    $result = [Windows.MessageBox]::Show(
        $script:MainWindow,
        "Quer ativar o modo escuro agora? Voce pode trocar depois pelo switch no rodape.",
        "Focus Guard",
        "YesNo",
        "Question"
    )
    $script:Config["theme"] = if ($result -eq "Yes") { "dark" } else { "light" }
    $script:Config["theme_prompted"] = $true
    Save-Config
    Apply-Theme
}

function Show-Splash {
    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStartupLocation="CenterScreen"
        ResizeMode="NoResize"
        Width="540" Height="360"
        Background="Transparent"
        AllowsTransparency="True"
        WindowStyle="None">
  <Border CornerRadius="30" Background="#101826" Padding="32">
    <Grid>
      <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center">
        <Canvas Width="118" Height="118" Margin="0,0,0,16">
          <Ellipse Width="112" Height="112" Canvas.Left="3" Canvas.Top="3" Fill="#1E2B3C"/>
          <Path Data="M69,12 C35,24 18,61 33,98 C58,81 87,45 69,12 Z" Fill="#EAF7FF" Stroke="#0B2437" StrokeThickness="3"/>
          <Path Data="M69,12 C61,41 49,68 33,98" Stroke="#0B2437" StrokeThickness="3" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          <Path Data="M62,30 L39,46 M58,44 L34,61 M52,59 L31,76 M70,27 L83,39 M65,43 L79,55 M59,59 L70,70" Stroke="#1E6AA8" StrokeThickness="2" StrokeStartLineCap="Round"/>
          <Path Data="M33,98 L24,110" Stroke="#0B2437" StrokeThickness="4" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
        </Canvas>
        <TextBlock Text="Focus Guard" Foreground="#F8FAFC" FontFamily="Segoe UI" FontSize="34" FontWeight="SemiBold" HorizontalAlignment="Center"/>
        <TextBlock Text="Foco sem ruido" Foreground="#93C5FD" FontFamily="Segoe UI" FontSize="14" HorizontalAlignment="Center" Margin="0,8,0,24"/>
        <ProgressBar x:Name="SplashProgress" Width="250" Height="6" Minimum="0" Maximum="100" Value="0" Foreground="#10B981" Background="#293548"/>
      </StackPanel>
    </Grid>
  </Border>
</Window>
"@
    [xml]$xml = $xaml
    $splash = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xml))
    $progress = $splash.FindName("SplashProgress")
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(22)
    $step = 0
    $timer.Add_Tick({
        $script:SplashStep += 1
        $progress.Value = [Math]::Min(100, $script:SplashStep * 2.8)
        if ($progress.Value -ge 100) {
            $timer.Stop()
            $splash.Close()
        }
    })
    $script:SplashStep = $step
    $timer.Start()
    $null = $splash.ShowDialog()
}

function New-MainWindow {
    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Focus Guard" Width="1080" Height="760" MinWidth="980" MinHeight="650"
        WindowStartupLocation="CenterScreen" Background="#DFE9F3">
  <Window.Resources>
    <Style x:Key="RoundedButton" TargetType="Button">
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="14,8"/>
      <Setter Property="Foreground" Value="#102033"/>
      <Setter Property="Background" Value="#F2F6FA"/>
      <Setter Property="FontFamily" Value="Segoe UI"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="{TemplateBinding Background}" CornerRadius="12" Padding="{TemplateBinding Padding}" TextElement.Foreground="{TemplateBinding Foreground}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="True" TextElement.Foreground="{TemplateBinding Foreground}"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="InputBox" TargetType="TextBox">
      <Setter Property="Height" Value="38"/>
      <Setter Property="Padding" Value="10,7"/>
      <Setter Property="BorderBrush" Value="#C4D4E3"/>
      <Setter Property="Background" Value="#FFFFFF"/>
      <Setter Property="FontFamily" Value="Segoe UI"/>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Height" Value="38"/>
      <Setter Property="FontFamily" Value="Segoe UI"/>
      <Setter Property="Background" Value="#FFFFFF"/>
      <Setter Property="HorizontalContentAlignment" Value="Center"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="ItemContainerStyle">
        <Setter.Value>
          <Style TargetType="ComboBoxItem">
            <Setter Property="HorizontalContentAlignment" Value="Center"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
          </Style>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="DayToggle" TargetType="ToggleButton">
      <Setter Property="Width" Value="54"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="Margin" Value="0,0,8,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#334155"/>
      <Setter Property="Background" Value="#E8EEF5"/>
      <Setter Property="BorderBrush" Value="#C4D4E3"/>
      <Setter Property="FontFamily" Value="Segoe UI"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Border x:Name="DayBorder" CornerRadius="17" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" TextElement.Foreground="{TemplateBinding Foreground}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="DayBorder" Property="Background" Value="#10B981"/>
                <Setter Property="Foreground" Value="White"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="DayBorder" Property="Opacity" Value="1"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="FontFamily" Value="Segoe UI"/>
      <Setter Property="Foreground" Value="#334155"/>
      <Setter Property="Margin" Value="0,0,10,8"/>
    </Style>
  </Window.Resources>
  <Grid x:Name="RootGrid" Margin="22">
    <Grid.RowDefinitions>
      <RowDefinition Height="92"/>
      <RowDefinition Height="150"/>
      <RowDefinition Height="48"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="56"/>
    </Grid.RowDefinitions>

    <Border x:Name="HeaderCard" Grid.Row="0" CornerRadius="24" Background="#F2F6FA" BorderBrush="#C4D4E3" BorderThickness="1" Padding="22,16">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal">
          <Canvas Width="58" Height="58" Margin="0,0,14,0">
            <Ellipse Width="56" Height="56" Canvas.Left="1" Canvas.Top="1" Fill="#D8EAFE"/>
            <Path Data="M35,6 C17,13 8,32 16,51 C29,42 44,23 35,6 Z" Fill="#F8FBFF" Stroke="#0B2437" StrokeThickness="2"/>
            <Path Data="M35,6 C31,22 25,38 16,51" Stroke="#0B2437" StrokeThickness="2"/>
            <Path Data="M31,16 L20,24 M29,24 L17,32 M26,33 L15,41 M36,17 L43,23 M33,25 L41,31" Stroke="#1E6AA8" StrokeThickness="1.5"/>
            <Path Data="M16,51 L11,57" Stroke="#0B2437" StrokeThickness="2.5"/>
          </Canvas>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="Focus Guard" FontFamily="Segoe UI" FontSize="26" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="Bloqueios, foco e tempo de uso" FontFamily="Segoe UI" FontSize="13" Foreground="#526170"/>
          </StackPanel>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <Border x:Name="FocusChip" CornerRadius="18" Background="#E2E8F0" Padding="14,8" Margin="0,0,10,0">
            <TextBlock x:Name="FocusChipText" Text="Foco desligado" FontFamily="Segoe UI" FontWeight="SemiBold" Foreground="#334155"/>
          </Border>
        </StackPanel>
      </Grid>
    </Border>

    <Border x:Name="TimerCard" Grid.Row="1" CornerRadius="24" Background="#102033" Padding="24" Margin="0,16,0,0">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel>
          <TextBlock x:Name="SessionLabel" Text="Sessao atual" Foreground="#93C5FD" FontFamily="Segoe UI" FontSize="13"/>
          <TextBlock x:Name="TimerText" Text="25:00" Foreground="#F8FAFC" FontFamily="Segoe UI" FontSize="54" FontWeight="SemiBold" Margin="0,2,0,4"/>
          <ProgressBar x:Name="FocusProgress" Height="8" Minimum="0" Maximum="100" Value="0" Foreground="#10B981" Background="#26364A"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock x:Name="MinutesLabel" Text="Min" Foreground="#CBD5E1" FontFamily="Segoe UI" VerticalAlignment="Center" Margin="0,0,8,0"/>
          <TextBox x:Name="MinutesBox" Width="58" Style="{StaticResource InputBox}" Text="25" Margin="0,0,12,0"/>
          <Button x:Name="StartButton" Content="Iniciar" Style="{StaticResource RoundedButton}" Background="#10B981" Foreground="White" Margin="0,0,8,0"/>
          <Button x:Name="StopButton" Content="Parar" Style="{StaticResource RoundedButton}" Background="#D96A5F" Foreground="White"/>
        </StackPanel>
      </Grid>
    </Border>

    <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="4,16,4,0">
      <Button x:Name="SitesTab" Content="Sites" Style="{StaticResource RoundedButton}" Background="#102033" Foreground="White" Margin="0,0,8,0"/>
      <Button x:Name="AppsTab" Content="Apps" Style="{StaticResource RoundedButton}" Background="#F2F6FA" Margin="0,0,8,0"/>
      <Button x:Name="TempoTab" Content="Tempo" Style="{StaticResource RoundedButton}" Background="#F2F6FA" Margin="0,0,8,0"/>
      <Button x:Name="ManualTab" Content="Manual" Style="{StaticResource RoundedButton}" Background="#F2F6FA"/>
    </StackPanel>

    <Grid Grid.Row="3" Margin="0,16,0,0">
      <Border x:Name="SitesPanel" CornerRadius="24" Background="#F2F6FA" BorderBrush="#C4D4E3" BorderThickness="1" Padding="20">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="170"/>
              <ColumnDefinition Width="120"/>
              <ColumnDefinition Width="110"/>
            </Grid.ColumnDefinitions>
            <TextBox x:Name="SiteInput" Style="{StaticResource InputBox}" Grid.Column="0" Margin="0,0,10,0"/>
            <ComboBox x:Name="SiteMode" Grid.Column="1" Margin="0,0,10,0"/>
            <Button x:Name="SaveSiteButton" Content="Salvar regra" Grid.Column="2" Style="{StaticResource RoundedButton}" Background="#10B981" Foreground="White" Margin="0,0,10,0"/>
            <Button x:Name="RemoveSiteButton" Content="Remover" Grid.Column="3" Style="{StaticResource RoundedButton}" Background="#E8EEF5"/>
          </Grid>
          <StackPanel Grid.Row="1" Margin="0,14,0,10">
            <WrapPanel x:Name="SiteDays"/>
            <DockPanel>
              <TextBlock Text="Datas extras" Foreground="#526170" FontFamily="Segoe UI" VerticalAlignment="Center" Margin="0,0,10,0"/>
              <TextBox x:Name="SiteDates" Style="{StaticResource InputBox}"/>
            </DockPanel>
          </StackPanel>
          <ListView x:Name="SiteList" Grid.Row="2" BorderThickness="0" Background="#FFFFFF">
            <ListView.View>
              <GridView>
                <GridViewColumn Header="Site" DisplayMemberBinding="{Binding Name}" Width="260"/>
                <GridViewColumn Header="Regra" DisplayMemberBinding="{Binding Mode}" Width="160"/>
                <GridViewColumn Header="Dias liberados" DisplayMemberBinding="{Binding Days}" Width="180"/>
                <GridViewColumn Header="Datas extras" DisplayMemberBinding="{Binding Dates}" Width="220"/>
              </GridView>
            </ListView.View>
          </ListView>
          <Button x:Name="ApplySitesButton" Grid.Row="3" Content="Aplicar bloqueio forte de sites" HorizontalAlignment="Left" Margin="0,12,0,0" Style="{StaticResource RoundedButton}" Background="#E8EEF5"/>
        </Grid>
      </Border>

      <Border x:Name="AppsPanel" CornerRadius="24" Background="#F2F6FA" BorderBrush="#C4D4E3" BorderThickness="1" Padding="20" Visibility="Collapsed">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="170"/>
              <ColumnDefinition Width="120"/>
              <ColumnDefinition Width="110"/>
            </Grid.ColumnDefinitions>
            <TextBox x:Name="AppInput" Style="{StaticResource InputBox}" Grid.Column="0" Margin="0,0,10,0"/>
            <ComboBox x:Name="AppMode" Grid.Column="1" Margin="0,0,10,0"/>
            <Button x:Name="SaveAppButton" Content="Salvar regra" Grid.Column="2" Style="{StaticResource RoundedButton}" Background="#10B981" Foreground="White" Margin="0,0,10,0"/>
            <Button x:Name="RemoveAppButton" Content="Remover" Grid.Column="3" Style="{StaticResource RoundedButton}" Background="#E8EEF5"/>
          </Grid>
          <StackPanel Grid.Row="1" Margin="0,14,0,10">
            <WrapPanel x:Name="AppDays"/>
            <DockPanel>
              <TextBlock Text="Datas extras" Foreground="#526170" FontFamily="Segoe UI" VerticalAlignment="Center" Margin="0,0,10,0"/>
              <TextBox x:Name="AppDates" Style="{StaticResource InputBox}"/>
            </DockPanel>
          </StackPanel>
          <ListView x:Name="AppList" Grid.Row="2" BorderThickness="0" Background="#FFFFFF">
            <ListView.View>
              <GridView>
                <GridViewColumn Header="App" DisplayMemberBinding="{Binding Name}" Width="260"/>
                <GridViewColumn Header="Regra" DisplayMemberBinding="{Binding Mode}" Width="160"/>
                <GridViewColumn Header="Dias liberados" DisplayMemberBinding="{Binding Days}" Width="180"/>
                <GridViewColumn Header="Datas extras" DisplayMemberBinding="{Binding Dates}" Width="220"/>
              </GridView>
            </ListView.View>
          </ListView>
        </Grid>
      </Border>

      <Border x:Name="TempoPanel" CornerRadius="24" Background="#F2F6FA" BorderBrush="#C4D4E3" BorderThickness="1" Padding="20" Visibility="Collapsed">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <StackPanel Orientation="Horizontal">
            <Button x:Name="RefreshUsageButton" Content="Atualizar" Style="{StaticResource RoundedButton}" Background="#E8EEF5" Margin="0,0,8,0"/>
            <Button x:Name="ResetUsageButton" Content="Zerar tempos" Style="{StaticResource RoundedButton}" Background="#D96A5F" Foreground="White"/>
          </StackPanel>
          <ScrollViewer Grid.Row="1" Margin="0,14,0,0">
            <StackPanel x:Name="UsageCards"/>
          </ScrollViewer>
        </Grid>
      </Border>

      <Border x:Name="ManualPanel" CornerRadius="24" Background="#F2F6FA" BorderBrush="#C4D4E3" BorderThickness="1" Padding="22" Visibility="Collapsed">
        <ScrollViewer>
          <StackPanel>
            <TextBlock Text="Manual rapido" FontFamily="Segoe UI" FontSize="24" FontWeight="SemiBold" Foreground="#102033" Margin="0,0,0,14"/>
            <TextBlock Text="Foco" FontFamily="Segoe UI" FontSize="16" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="Escolha os minutos e clique em Iniciar. Apps e sites marcados como So no foco ficam bloqueados ate o timer acabar ou voce clicar em Parar." TextWrapping="Wrap" Foreground="#526170" Margin="0,4,0,14"/>
            <TextBlock Text="Apps" FontFamily="Segoe UI" FontSize="16" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="Digite o processo, por exemplo discord.exe, escolha a regra e salve. Sempre bloqueado pede a senha do app para editar, remover ou criar." TextWrapping="Wrap" Foreground="#526170" Margin="0,4,0,14"/>
            <TextBlock Text="Sites" FontFamily="Segoe UI" FontSize="16" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="Digite dominios como youtube.com. Sem Windows admin o app tenta bloqueio leve no navegador; com Windows admin ele aplica o bloqueio forte pelo arquivo hosts." TextWrapping="Wrap" Foreground="#526170" Margin="0,4,0,14"/>
            <TextBlock Text="Dias e datas" FontFamily="Segoe UI" FontSize="16" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="Em Sempre bloqueado, marque os dias em que o item fica liberado. Datas extras usam o formato AAAA-MM-DD e liberam apenas aquele dia." TextWrapping="Wrap" Foreground="#526170" Margin="0,4,0,14"/>
            <TextBlock Text="Senha do app" FontFamily="Segoe UI" FontSize="16" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="A senha protege regras permanentes dentro do app. Ela nao substitui a permissao Windows admin, que so serve para alterar arquivos protegidos do sistema." TextWrapping="Wrap" Foreground="#526170" Margin="0,4,0,14"/>
            <TextBlock Text="Tempo" FontFamily="Segoe UI" FontSize="16" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="Mostra quanto tempo cada aplicativo ficou em primeiro plano enquanto o Focus Guard estava aberto." TextWrapping="Wrap" Foreground="#526170" Margin="0,4,0,14"/>
            <TextBlock Text="Tema" FontFamily="Segoe UI" FontSize="16" FontWeight="SemiBold" Foreground="#102033"/>
            <TextBlock Text="Use o switch Escuro no rodape para alternar entre modo claro e escuro. O app lembra sua escolha." TextWrapping="Wrap" Foreground="#526170"/>
          </StackPanel>
        </ScrollViewer>
      </Border>
    </Grid>

    <Grid Grid.Row="4" Margin="4,12,4,0" VerticalAlignment="Center">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="AdminButton" Content="Windows admin" Style="{StaticResource RoundedButton}" Background="#E8EEF5" Padding="10,5" Margin="0,0,8,0"/>
        <Button x:Name="PasswordButton" Content="Senha do app" Style="{StaticResource RoundedButton}" Background="#E8EEF5" Padding="10,5"/>
      </StackPanel>
      <TextBlock x:Name="StatusText" Grid.Column="1" Text="" FontFamily="Segoe UI" Foreground="#526170" VerticalAlignment="Center" Margin="14,0,14,0" TextTrimming="CharacterEllipsis"/>
      <StackPanel Grid.Column="2" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
        <Border x:Name="ThemeSwitchTrack" Width="58" Height="30" CornerRadius="15" Background="#CBD5E1" Cursor="Hand">
          <Grid>
            <Ellipse x:Name="ThemeSwitchKnob" Width="22" Height="22" Fill="#FFFFFF" HorizontalAlignment="Left" VerticalAlignment="Center" Margin="4,0,0,0"/>
          </Grid>
        </Border>
      </StackPanel>
    </Grid>
  </Grid>
</Window>
"@
    [xml]$xml = $xaml
    return [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xml))
}

function Bind-ControlNames {
    param($Window)
    $names = @(
        "FocusChip","FocusChipText","AdminButton","SessionLabel","TimerText","FocusProgress","MinutesBox","MinutesLabel","StartButton","StopButton",
        "RootGrid","HeaderCard","TimerCard","SitesTab","AppsTab","TempoTab","ManualTab","SitesPanel","AppsPanel","TempoPanel","ManualPanel",
        "SiteInput","SiteMode","SaveSiteButton","RemoveSiteButton","SiteDays","SiteDates","SiteList","ApplySitesButton",
        "AppInput","AppMode","SaveAppButton","RemoveAppButton","AppDays","AppDates","AppList",
        "RefreshUsageButton","ResetUsageButton","UsageCards","StatusText","ThemeSwitchTrack","ThemeSwitchKnob","PasswordButton"
    )
    foreach ($name in $names) { $script:Controls[$name] = $Window.FindName($name) }
}

function Add-DayChecks {
    param($Panel)
    $Panel.Children.Clear()
    for ($i = 0; $i -lt 7; $i++) {
        $check = New-Object Windows.Controls.Primitives.ToggleButton
        $check.Content = $script:DayLabels[$i]
        $check.Tag = $i
        $check.Style = $Panel.FindResource("DayToggle")
        $check.Add_Click({ Apply-DayButtonTheme "Site"; Apply-DayButtonTheme "App" })
        $Panel.Children.Add($check) | Out-Null
    }
}

function Get-DayChecks {
    param($Panel)
    $days = @()
    foreach ($child in $Panel.Children) {
        if ($child.IsChecked) { $days += [int]$child.Tag }
    }
    return $days
}

function Set-DayChecks {
    param($Panel, $Days)
    $set = @(Normalize-Days $Days)
    foreach ($child in $Panel.Children) {
        $child.IsChecked = $set -contains [int]$child.Tag
    }
    Apply-DayButtonTheme "Site"
    Apply-DayButtonTheme "App"
}

function Set-Tab {
    param([string]$Name)
    $script:CurrentTab = $Name
    $palette = Get-ThemePalette $script:Config["theme"]
    $tabs = @("Sites", "Apps", "Tempo", "Manual")
    foreach ($tab in $tabs) {
        $button = $script:Controls["${tab}Tab"]
        $panel = $script:Controls["${tab}Panel"]
        if ($tab -eq $Name) {
            $button.Background = Brush $palette.TabActive
            Set-ControlTextColor $button $palette.TabActiveText
            $panel.Visibility = "Visible"
        } else {
            $button.Background = Brush $palette.TabIdle
            Set-ControlTextColor $button $palette.Text
            $panel.Visibility = "Collapsed"
        }
    }
}

function Update-ModeInputs {
    param([string]$Kind)
    $modeBox = $script:Controls["${Kind}Mode"]
    $dates = $script:Controls["${Kind}Dates"]
    $days = $script:Controls["${Kind}Days"]
    $enabled = ($script:LabelModes[$modeBox.Text] -eq "always")
    $dates.IsEnabled = $true
    foreach ($child in $days.Children) { $child.IsEnabled = $true }
    Apply-DayButtonTheme $Kind
}

function Apply-DayButtonTheme {
    param([string]$Kind)
    if (-not $script:Controls["${Kind}Days"]) { return }
    $palette = Get-ThemePalette $script:Config["theme"]
    foreach ($child in $script:Controls["${Kind}Days"].Children) {
        if ($child.IsChecked) {
            $child.Background = Brush "#10B981"
            $child.BorderBrush = Brush "#10B981"
            $child.Foreground = Brush "#FFFFFF"
        } elseif ($child.IsEnabled) {
            $child.Background = Brush $palette.ButtonNeutral
            $child.BorderBrush = Brush $palette.Border
            $child.Foreground = Brush $palette.Text
        } else {
            $child.Background = Brush $palette.ButtonNeutral
            $child.BorderBrush = Brush $palette.Border
            $child.Foreground = Brush $palette.Muted
        }
    }
}

function Find-Rule {
    param($List, [string]$Name)
    return @($List | Where-Object { $_["name"] -eq $Name } | Select-Object -First 1)[0]
}

function Save-RuleFromUi {
    param([string]$Kind)
    $isSite = $Kind -eq "Site"
    $input = $script:Controls["${Kind}Input"].Text
    $name = if ($isSite) { Normalize-Site $input } else { Normalize-AppName $input }
    if (-not $name) {
        Set-Status "Nome invalido."
        return
    }
    $mode = $script:LabelModes[$script:Controls["${Kind}Mode"].Text]
    if (-not $mode) { $mode = "focus" }
    $days = if ($mode -eq "always") { Get-DayChecks $script:Controls["${Kind}Days"] } else { @() }
    $dates = if ($mode -eq "always") { Normalize-Dates (Split-DateText $script:Controls["${Kind}Dates"].Text) } else { @() }
    $newRule = New-Rule -Name $name -Mode $mode -AllowedDays $days -AllowedDates $dates
    $key = if ($isSite) { "sites" } else { "apps" }
    $oldRule = Find-Rule $script:Config[$key] $name
    if (($mode -eq "always") -or ($oldRule -and $oldRule["mode"] -eq "always")) {
        if (-not (Ensure-AppPassword)) {
            Set-Status "Alteracao protegida cancelada."
            return
        }
    }
    $script:Config[$key] = @($script:Config[$key] | Where-Object { $_["name"] -ne $name })
    $script:Config[$key] += $newRule
    $script:Config[$key] = @($script:Config[$key] | Sort-Object name)
    Save-Config
    Refresh-Rules
    Clear-RuleInputs $Kind
    if ($isSite) { Set-HostsBlocks (Get-ForbiddenSitesNow) }
    Set-Status "Regra salva: $name"
}

function Remove-RuleFromUi {
    param([string]$Kind)
    $isSite = $Kind -eq "Site"
    $list = $script:Controls["${Kind}List"]
    if (-not $list.SelectedItem) { return }
    $name = $list.SelectedItem.Name
    $key = if ($isSite) { "sites" } else { "apps" }
    $oldRule = Find-Rule $script:Config[$key] $name
    if ($oldRule -and $oldRule["mode"] -eq "always") {
        if (-not (Ensure-AppPassword)) {
            Set-Status "Remocao protegida cancelada."
            return
        }
    }
    $script:Config[$key] = @($script:Config[$key] | Where-Object { $_["name"] -ne $name })
    Save-Config
    Refresh-Rules
    Clear-RuleInputs $Kind
    if ($isSite) { Set-HostsBlocks (Get-ForbiddenSitesNow) }
    Set-Status "Regra removida: $name"
}

function Clear-RuleInputs {
    param([string]$Kind)
    $script:Controls["${Kind}Input"].Text = ""
    $script:Controls["${Kind}Mode"].SelectedIndex = 0
    $script:Controls["${Kind}Dates"].Text = ""
    Set-DayChecks $script:Controls["${Kind}Days"] @()
    Update-ModeInputs $Kind
}

function Load-SelectedRule {
    param([string]$Kind)
    $isSite = $Kind -eq "Site"
    $list = $script:Controls["${Kind}List"]
    if (-not $list.SelectedItem) { return }
    $name = $list.SelectedItem.Name
    $key = if ($isSite) { "sites" } else { "apps" }
    $rule = Find-Rule $script:Config[$key] $name
    if (-not $rule) { return }
    $script:Controls["${Kind}Input"].Text = $rule["name"]
    $script:Controls["${Kind}Mode"].Text = $script:ModeLabels[$rule["mode"]]
    $script:Controls["${Kind}Dates"].Text = (@(Normalize-Dates $rule["allowed_dates"]) -join ", ")
    Set-DayChecks $script:Controls["${Kind}Days"] $rule["allowed_days"]
    Update-ModeInputs $Kind
}

function Refresh-Rules {
    $script:Controls.SiteList.Items.Clear()
    foreach ($rule in @($script:Config["sites"] | Sort-Object name)) {
        $script:Controls.SiteList.Items.Add([pscustomobject]@{
            Name = $rule["name"]
            Mode = $script:ModeLabels[$rule["mode"]]
            Days = Format-Days $rule["allowed_days"]
            Dates = Format-Dates $rule["allowed_dates"]
        }) | Out-Null
    }
    $script:Controls.AppList.Items.Clear()
    foreach ($rule in @($script:Config["apps"] | Sort-Object name)) {
        $script:Controls.AppList.Items.Add([pscustomobject]@{
            Name = $rule["name"]
            Mode = $script:ModeLabels[$rule["mode"]]
            Days = Format-Days $rule["allowed_days"]
            Dates = Format-Dates $rule["allowed_dates"]
        }) | Out-Null
    }
}

function Refresh-Usage {
    $panel = $script:Controls.UsageCards
    $panel.Children.Clear()
    $palette = Get-ThemePalette $script:Config["theme"]
    $items = @()
    if (-not $script:Config["usage"].ContainsKey("sites")) { $script:Config["usage"]["sites"] = @{} }
    foreach ($key in $script:Config["usage"]["sites"].Keys) {
        $items += [pscustomobject]@{ Name = $key; Display = "site: $key"; Seconds = [double]$script:Config["usage"]["sites"][$key]; Kind = "site" }
    }
    foreach ($key in $script:Config["usage"]["apps"].Keys) {
        $items += [pscustomobject]@{ Name = $key; Display = "app: $key"; Seconds = [double]$script:Config["usage"]["apps"][$key]; Kind = "app" }
    }
    foreach ($item in @($items | Sort-Object Seconds -Descending | Select-Object -First 30)) {
        $border = New-Object Windows.Controls.Border
        $border.CornerRadius = 16
        $border.Background = Brush $palette.PanelAlt
        $border.BorderBrush = Brush $palette.Border
        $border.BorderThickness = 1
        $border.Padding = 14
        $border.Margin = "0,0,0,10"
        $grid = New-Object Windows.Controls.Grid
        $grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = "46" }))
        $grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = "*" }))
        $grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = "100" }))
        $badge = New-Object Windows.Controls.Border
        $badge.CornerRadius = 18
        $badge.Width = 36
        $badge.Height = 36
        $badge.Background = Brush $(if ($item.Kind -eq "site") { "#FBBF24" } else { $palette.Badge })
        $letter = New-Object Windows.Controls.TextBlock
        $letter.Text = if ($item.Kind -eq "site") { "W" } else { ($item.Name.Substring(0,1)).ToUpperInvariant() }
        $letter.HorizontalAlignment = "Center"
        $letter.VerticalAlignment = "Center"
        $letter.FontWeight = "SemiBold"
        $letter.Foreground = Brush $(if ($item.Kind -eq "site") { "#102033" } else { $palette.BadgeText })
        $badge.Child = $letter
        $name = New-Object Windows.Controls.TextBlock
        $name.Text = $item.Display
        $name.FontFamily = "Segoe UI"
        $name.FontSize = 14
        $name.Foreground = Brush $palette.Text
        $name.VerticalAlignment = "Center"
        $time = New-Object Windows.Controls.TextBlock
        $time.Text = Format-Time $item.Seconds
        $time.FontFamily = "Segoe UI"
        $time.FontSize = 14
        $time.FontWeight = "SemiBold"
        $time.Foreground = "#10B981"
        $time.HorizontalAlignment = "Right"
        $time.VerticalAlignment = "Center"
        [Windows.Controls.Grid]::SetColumn($badge, 0)
        [Windows.Controls.Grid]::SetColumn($name, 1)
        [Windows.Controls.Grid]::SetColumn($time, 2)
        $grid.Children.Add($badge) | Out-Null
        $grid.Children.Add($name) | Out-Null
        $grid.Children.Add($time) | Out-Null
        $border.Child = $grid
        $panel.Children.Add($border) | Out-Null
    }
}

function Update-TimerUi {
    $minutes = 25
    [int]::TryParse($script:Controls.MinutesBox.Text, [ref]$minutes) | Out-Null
    if ($script:FocusActive -and $script:FocusEnd) {
        $remaining = [Math]::Max(0, [int](New-TimeSpan -Start (Get-Date) -End $script:FocusEnd).TotalSeconds)
        $script:Controls.TimerText.Text = Format-Time $remaining
        $total = [Math]::Max(1, $minutes * 60)
        $script:Controls.FocusProgress.Value = [Math]::Max(0, [Math]::Min(100, (($total - $remaining) / $total) * 100))
        $script:Controls.FocusChipText.Text = "Foco ativo"
        $script:Controls.FocusChip.Background = if ($script:Pulse) { "#10B981" } else { "#34D399" }
        $script:Controls.FocusChipText.Foreground = "White"
        if ($remaining -le 0) { Stop-Focus }
    } else {
        $script:Controls.TimerText.Text = "{0:00}:00" -f $minutes
        $script:Controls.FocusProgress.Value = 0
        $script:Controls.FocusChipText.Text = "Foco desligado"
        $script:Controls.FocusChip.Background = "#E2E8F0"
        $script:Controls.FocusChipText.Foreground = "#334155"
    }
}

function Start-Focus {
    $minutes = 25
    [int]::TryParse($script:Controls.MinutesBox.Text, [ref]$minutes) | Out-Null
    $minutes = [Math]::Max(0, [Math]::Min(240, $minutes))
    $script:Controls.MinutesBox.Text = "$minutes"
    $script:Config["session_minutes"] = $minutes
    $script:FocusActive = $true
    $script:FocusEnd = if ($minutes -gt 0) { (Get-Date).AddMinutes($minutes) } else { $null }
    Save-Config
    Set-HostsBlocks (Get-ForbiddenSitesNow)
    Set-Status "Foco iniciado."
}

function Stop-Focus {
    $script:FocusActive = $false
    $script:FocusEnd = $null
    Set-HostsBlocks (Get-ForbiddenSitesNow)
    Set-Status "Foco parado."
}

function Monitor-Tick {
    $info = Get-ActiveWindowInfo
    if ($info) {
        $app = $info.exe
        $title = $info.title
        if (-not $script:Config["usage"]["apps"].ContainsKey($app)) { $script:Config["usage"]["apps"][$app] = 0 }
        $script:Config["usage"]["apps"][$app] = [double]$script:Config["usage"]["apps"][$app] + 1
        if ($title) {
            $windowKey = "$app | $title"
            if (-not $script:Config["usage"]["windows"].ContainsKey($windowKey)) { $script:Config["usage"]["windows"][$windowKey] = 0 }
            $script:Config["usage"]["windows"][$windowKey] = [double]$script:Config["usage"]["windows"][$windowKey] + 1
        }
        $host = Get-HostFromUrlText $info.url
        if ($host) {
            if (-not $script:Config["usage"].ContainsKey("sites")) { $script:Config["usage"]["sites"] = @{} }
            if (-not $script:Config["usage"]["sites"].ContainsKey($host)) { $script:Config["usage"]["sites"][$host] = 0 }
            $script:Config["usage"]["sites"][$host] = [double]$script:Config["usage"]["sites"][$host] + 1
        }
    }

    $blockedApps = @(Get-BlockedAppsNow)
    if ($blockedApps.Count -gt 0) {
        foreach ($process in Get-Process -ErrorAction SilentlyContinue) {
            $exe = ($process.ProcessName.ToLowerInvariant() + ".exe")
            if ($blockedApps -contains $exe -and $process.Id -ne $PID) {
                try {
                    Stop-Process -Id $process.Id -Force -ErrorAction Stop
                    Set-Status "App bloqueado fechado: $exe"
                } catch {}
            }
        }
    }

    $blockedSites = @(Get-ForbiddenSitesNow)
    $matchedSite = Test-SiteMatchesBrowser -Info $info -Sites $blockedSites
    if ($matchedSite) {
        Redirect-BrowserToSafeSite -Info $info -MatchedSite $matchedSite | Out-Null
    }

    $script:Pulse = -not $script:Pulse
    Update-TimerUi
    if ($script:CurrentTab -eq "Tempo") {
        Refresh-Usage
    }
    if (((Get-Date) - $script:LastSave).TotalSeconds -ge 30) {
        Save-Config
        $script:LastSave = Get-Date
        Refresh-Usage
    }
}

function Wire-Events {
    $script:Controls.SitesTab.Add_Click({ Set-Tab "Sites" })
    $script:Controls.AppsTab.Add_Click({ Set-Tab "Apps" })
    $script:Controls.TempoTab.Add_Click({ Set-Tab "Tempo"; Refresh-Usage })
    $script:Controls.ManualTab.Add_Click({ Set-Tab "Manual" })
    $script:Controls.ThemeSwitchTrack.Add_MouseLeftButtonUp({ Toggle-Theme })
    $script:Controls.StartButton.Add_Click({ Start-Focus })
    $script:Controls.StopButton.Add_Click({ Stop-Focus })
    $script:Controls.AdminButton.Add_Click({ Restart-AsWindowsAdmin })
    $script:Controls.PasswordButton.Add_Click({ Set-NewPassword })
    $script:Controls.SaveSiteButton.Add_Click({ Save-RuleFromUi "Site" })
    $script:Controls.RemoveSiteButton.Add_Click({ Remove-RuleFromUi "Site" })
    $script:Controls.SaveAppButton.Add_Click({ Save-RuleFromUi "App" })
    $script:Controls.RemoveAppButton.Add_Click({ Remove-RuleFromUi "App" })
    $script:Controls.ApplySitesButton.Add_Click({
        $script:ManualSiteBlock = $true
        Set-HostsBlocks (Get-ForbiddenSitesNow)
        Set-Status "Bloqueio de sites ativo enquanto o app estiver aberto."
    })
    $script:Controls.RefreshUsageButton.Add_Click({ Refresh-Usage })
    $script:Controls.ResetUsageButton.Add_Click({
        $result = [Windows.MessageBox]::Show("Zerar todos os tempos salvos?", "Focus Guard", "YesNo", "Question")
        if ($result -eq "Yes") {
            $script:Config["usage"] = @{ apps = @{}; windows = @{}; sites = @{} }
            Save-Config
            Refresh-Usage
            Set-Status "Tempos zerados."
        }
    })
    $script:Controls.SiteMode.Add_SelectionChanged({ Update-ModeInputs "Site" })
    $script:Controls.AppMode.Add_SelectionChanged({ Update-ModeInputs "App" })
    $script:Controls.SiteList.Add_SelectionChanged({ Load-SelectedRule "Site" })
    $script:Controls.AppList.Add_SelectionChanged({ Load-SelectedRule "App" })
}

function Initialize-App {
    $script:Config = Load-Config
    if ($SelfTest) {
        $testWindow = New-MainWindow
        if (-not $testWindow) { throw "Main window failed to load." }
        $script:MainWindow = $testWindow
        Bind-ControlNames $testWindow
        Add-DayChecks $script:Controls.SiteDays
        Add-DayChecks $script:Controls.AppDays
        foreach ($label in @("So no foco", "Sempre bloqueado")) {
            $script:Controls.SiteMode.Items.Add($label) | Out-Null
            $script:Controls.AppMode.Items.Add($label) | Out-Null
        }
        $script:Controls.SiteMode.SelectedIndex = 0
        $script:Controls.AppMode.SelectedIndex = 0
        $script:Controls.MinutesBox.Text = "" + $script:Config["session_minutes"]
        Refresh-Rules
        Refresh-Usage
        Update-TimerUi
        Apply-Theme
        "self test ok"
        return
    }
    Show-Splash
    $script:MainWindow = New-MainWindow
    Bind-ControlNames $script:MainWindow
    Add-DayChecks $script:Controls.SiteDays
    Add-DayChecks $script:Controls.AppDays
    foreach ($label in @("So no foco", "Sempre bloqueado")) {
        $script:Controls.SiteMode.Items.Add($label) | Out-Null
        $script:Controls.AppMode.Items.Add($label) | Out-Null
    }
    $script:Controls.SiteMode.SelectedIndex = 0
    $script:Controls.AppMode.SelectedIndex = 0
    $script:Controls.MinutesBox.Text = "" + $script:Config["session_minutes"]
    Wire-Events
    Refresh-Rules
    Refresh-Usage
    Update-ModeInputs "Site"
    Update-ModeInputs "App"
    Apply-Theme
    Prompt-ThemeChoice
    Set-Tab "Sites"
    Set-Status "Pronto."

    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $timer.Add_Tick({ Monitor-Tick })
    $timer.Start()
    $script:MainWindow.Add_Closing({
        Save-Config
        $timer.Stop()
    })
    $script:MainWindow.ShowDialog() | Out-Null
}

Initialize-App
