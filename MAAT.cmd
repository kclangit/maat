<# : MAAT.cmd - double-click to run. This top part is batch; the rest is PowerShell.
@echo off
setlocal
rem MAAT (Microsoft Azure Avoidance Tool)
rem Made by Casey Lang
title MAAT
set "MAAT_SELF=%~f0"
fltmc >nul 2>&1 && goto run

rem Not elevated yet. The elevated window can run as a different account that
rem cannot see where this file lives (mapped drive, network share), so elevate
rem a copy in this user's own temp folder. By default other users cannot write there.
set "MAAT_COPY=%TEMP%\MAAT.cmd"
copy /y "%~f0" "%MAAT_COPY%" >nul 2>&1 && set "MAAT_SELF=%MAAT_COPY%"
echo Asking for administrator rights...
rem conhost.exe gives the elevated step a classic console window, which the app hides once it opens.
powershell -NoProfile -Command "$q = [char]34; Start-Process conhost.exe -Verb RunAs -ArgumentList ('cmd.exe /c ' + $q + $env:MAAT_SELF + $q)"
if errorlevel 1 pause
exit /b

:run
powershell -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create((Get-Content -LiteralPath $env:MAAT_SELF -Raw)))"
if errorlevel 1 pause
exit /b
#>

# ============================ AVD SETTINGS ============================
# All optional. Left blank, the app reads every AVD host pool in every
# subscription your Azure sign-in can see, so nothing needs updating when
# session hosts are re-deployed and the same file works in any tenant.
$TenantId       = ''       # sign in to this tenant (if your account has several)
$SubscriptionId = ''       # only look in this subscription (faster)

# How the two switches start out.
$DefaultControl = $true    # $true = take control, $false = view only
$DefaultConsent = $true    # $true = the user is asked first, $false = /noConsentPrompt

# The title a new message starts with.
$DefaultMessageTitle = 'Message from your IT team'

# How often the lists re-read Azure by themselves, in seconds. 0 turns it off.
$AutoRefreshSeconds = 30

# Idle time is read from each session host directly, which needs the same network reach and
# rights as shadowing. $false skips it (the Idle column stays empty).
$ShowIdleTime = $true

# The time limit "Sign out idle" starts on, in minutes: 30, 60, 120, 240 or 480.
$DefaultIdleMinutes = 120

# Signing out this many people at once, or everyone at once, asks you to type the number first.
# 0 turns that off (you still get the list of names and a Yes / No).
$ConfirmByTypingFrom = 10
# ======================================================================

$RequiredModules = 'Az.Accounts', 'Az.DesktopVirtualization', 'Az.Resources'
$NameCache = [hashtable]::Synchronized(@{})   # sign-in name -> display name, kept while the app is open
$State = @{
    Components = @('Avd')
    Rows = @(); Hosts = @(); Pools = @(); Mine = $null; Loaded = (Get-Date)
    Busy = $false; Quiet = $false; Modals = 0; Owners = @()
    Worker = $null; Refreshing = $null; RefreshHandle = $null; RefreshAgain = $false
    RefreshStarted = (Get-Date); RefreshProblem = $null; BackgroundBroken = $false
    Window = $null; Ui = @{}; Dialog = $null; Composer = $null; Templates = @(); Timer = $null; DrainSet = @{}; IdleMissing = @(); IdlePicker = $null
}
# These read Azure and touch no window, so the background reader can run them too.
$ReaderFunctions = 'Add-DisplayNames', 'ConvertTo-Row', 'ConvertTo-HostRow', 'Format-Idle', 'Get-HostIdleTimes', 'Get-Data'

# First run only: installs whatever is missing into this user's own profile
# from the PowerShell Gallery. Nothing is asked and nothing is machine-wide.
function Install-MissingModules {
    $missing = @($RequiredModules | Where-Object { -not (Get-Module -ListAvailable -Name $_) })
    if (-not $missing) { return }
    Write-Host "First run for this account: installing $($missing -join ', ')."
    Write-Host 'This takes a few minutes and only happens once...'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $nuget = Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue |
            Where-Object { $_.Version -ge [version]'2.8.5.201' }
        if (-not $nuget) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force -ErrorAction Stop | Out-Null
        }
        Install-Module -Name $missing -Repository PSGallery -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
    } catch {
        throw "Could not install $($missing -join ', ') from the PowerShell Gallery: $($_.Exception.Message)"
    }
    Write-Host 'Installed.'
}

function Connect-Azure([switch]$Force) {
    $context = Get-AzContext
    $wrongTenant = $TenantId -and $context -and $context.Tenant.Id -ne $TenantId
    if ($context -and -not $Force -and -not $wrongTenant) { return }
    Write-Host 'Signing in to Azure (a sign-in window may open)...'
    $login = @{}
    if ($TenantId) { $login.Tenant = $TenantId }
    if ($SubscriptionId) { $login.Subscription = $SubscriptionId }
    Connect-AzAccount @login -ErrorAction Stop | Out-Null
}

# ------------------------------ reading Azure ------------------------------

# Azure only gives the sign-in name, so look the display names up in
# Entra ID, 15 at a time (the directory's limit for one "in" filter).
function Add-DisplayNames([string[]]$SignInNames) {
    $todo = @($SignInNames | Where-Object { $_ -and -not $NameCache.ContainsKey($_) } | Sort-Object -Unique)
    for ($i = 0; $i -lt $todo.Count; $i += 15) {
        $batch = @($todo[$i..([Math]::Min($i + 14, $todo.Count - 1))])
        $quoted = ($batch | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ','
        try {
            $found = @(Get-AzADUser -Filter "userPrincipalName in ($quoted)" -ErrorAction Stop)
        } catch {
            Write-Warning "Could not look up display names, showing sign-in names instead: $($_.Exception.Message)"
            return
        }
        foreach ($name in $batch) { $NameCache[$name] = '' }
        foreach ($user in $found) { $NameCache[$user.UserPrincipalName] = $user.DisplayName }
    }
}

# Azure names a session "hostpool/sessionhost/sessionId", which is all mstsc needs.
function ConvertTo-Row($Session) {
    $pool, $computer, $id = "$($Session.Name)" -split '/'
    $signIn = "$($Session.UserPrincipalName)"
    $account = "$($Session.ActiveDirectoryUserName)"
    $short = if ($account) { ($account -split '\\')[-1] } else { ($signIn -split '@')[0] }
    $display = if ($signIn -and $NameCache[$signIn]) { $NameCache[$signIn] } else { $short }
    $since = if ($Session.CreateTime) { ([datetime]$Session.CreateTime).ToLocalTime().ToString('g') } else { '' }
    $subscription = ''; $resourceGroup = ''
    if ("$($Session.Id)" -match '/subscriptions/([^/]+)/resourceGroups/([^/]+)/') { $subscription = $Matches[1]; $resourceGroup = $Matches[2] }
    [pscustomobject]@{
        Key           = "$pool/$computer/$id"
        # Plain strings throughout: WPF cannot sort a column that mixes plain and PowerShell-wrapped text.
        Name          = [string]$display
        Username      = [string]$short
        Owner         = [string]$(if ($signIn) { $signIn } else { $account })   # to tell if the session changes hands
        State         = "$($Session.SessionState)"
        Host          = [string]$computer
        Session       = [string]$id
        SignedIn      = [string]$since
        HostPool      = [string]$pool
        Subscription  = $subscription
        ResourceGroup = $resourceGroup
        IsMe          = $false
        Idle          = ''              # filled in by Get-Data once the host has been asked
        IdleSeconds   = [double]-1      # -1 = not known
    }
}

function ConvertTo-HostRow($SessionHost, [string]$Subscription, [string]$ResourceGroup, [string]$Pool, [int]$Limit) {
    $name = ("$($SessionHost.Name)" -split '/')[-1]
    $status = "$($SessionHost.Status)"
    $failedChecks = @($SessionHost.HealthCheckResult | Where-Object { "$($_.HealthCheckResult)" -eq 'HealthCheckFailed' } |
        ForEach-Object { "$($_.HealthCheckName)" -replace 'Check$', '' })
    $health = if ($failedChecks) { "Failed: $($failedChecks -join ', ')" } elseif ($status -eq 'Available') { 'All checks passed' } else { '' }
    $heartbeat = if ($SessionHost.LastHeartBeat) { ([datetime]$SessionHost.LastHeartBeat).ToLocalTime().ToString('g') } else { '' }
    # A pool's session limit applies to each of its hosts. Personal pools, and pools left "unlimited", have none worth showing.
    $count = [int]$SessionHost.Session
    $hasLimit = $Limit -gt 0 -and $Limit -lt 99999
    [pscustomobject]@{
        Key           = "$Pool/$name"
        Name          = [string]$name
        HostPool      = [string]$Pool
        Status        = $status
        StatusText    = ($status -creplace '(?<=[a-z])(?=[A-Z])', ' ')
        Sessions      = $count
        Users         = [string]$(if ($hasLimit) { "$count / $Limit" } else { "$count" })
        Limit         = [int]$(if ($hasLimit) { $Limit } else { 0 })
        Fill          = [double]$(if ($hasLimit) { [Math]::Min(1.0, $count / [double]$Limit) } else { 0 })   # how full, 0 to 1, for the bar
        Load          = [string]$(if (-not $hasLimit) { 'None' } elseif ($count -ge $Limit) { 'Full' } elseif ($count -ge 0.8 * $Limit) { 'High' } else { 'Normal' })
        Drain         = -not $SessionHost.AllowNewSession
        Health        = [string]$health
        Heartbeat     = [string]$heartbeat
        Subscription  = $Subscription
        ResourceGroup = $ResourceGroup
    }
}

function Format-Idle([double]$Seconds) {
    if ($Seconds -lt 0) { return '' }
    $span = [TimeSpan]::FromSeconds($Seconds)
    if ($span.TotalMinutes -lt 1) { 'under 1 min' }
    elseif ($span.TotalHours -lt 1) { "$($span.Minutes) min" }
    elseif ($span.TotalDays -lt 1) { "$($span.Hours) h $($span.Minutes) min" }
    else { "$([int][Math]::Floor($span.TotalDays)) d $($span.Hours) h" }
}

# Azure does not know how long a session has been idle, so the session host itself is asked,
# the way Task Manager's Users tab does. Returns the seconds for each session id, in the same
# order (-1 where the host would not say), or nothing at all if the host cannot be reached.
function Get-HostIdleTimes([string]$HostName, [int[]]$SessionIds) {
    if (-not ('Maat.Wts' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace Maat {
    public static class Wts {
        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr WTSOpenServerW(string name);
        [DllImport("wtsapi32.dll")] static extern void WTSCloseServer(IntPtr server);
        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool WTSQuerySessionInformationW(IntPtr server, int session, int what, out IntPtr data, out int size);
        [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr data);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct Info {
            public int State, SessionId, InBytes, OutBytes, InFrames, OutFrames, InCompressed, OutCompressed;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string WinStation;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 17)] public string Domain;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 21)] public string User;
            public long Connect, Disconnect, LastInput, Logon, Current;
        }

        // Seconds since each session was last used. An empty server name means this computer.
        public static double[] IdleSeconds(string server, int[] sessions) {
            double[] idle = new double[sessions.Length];
            IntPtr handle = String.IsNullOrEmpty(server) ? IntPtr.Zero : WTSOpenServerW(server);
            try {
                for (int i = 0; i < sessions.Length; i++) {
                    idle[i] = -1;
                    IntPtr data; int size;
                    if (!WTSQuerySessionInformationW(handle, sessions[i], 24, out data, out size)) continue;
                    try {
                        if (size < Marshal.SizeOf(typeof(Info))) continue;
                        Info info = (Info)Marshal.PtrToStructure(data, typeof(Info));
                        long since = info.LastInput;
                        // a disconnected session (state 4) has been idle at least since it was disconnected
                        if (info.State == 4 && info.Disconnect > 0 && (since <= 0 || info.Disconnect < since)) since = info.Disconnect;
                        if (since > 0 && info.Current >= since) idle[i] = (info.Current - since) / 10000000.0;
                    } finally { WTSFreeMemory(data); }
                }
            } finally { if (handle != IntPtr.Zero) WTSCloseServer(handle); }
            return idle;
        }
    }
}
'@
    }
    $local = ($HostName -split '\.')[0] -eq $env:COMPUTERNAME
    if (-not $local) {
        # Knock first: asking a host that is switched off would otherwise hang for a long time.
        $knock = New-Object System.Net.Sockets.TcpClient
        try {
            $waiting = $knock.BeginConnect($HostName, 445, $null, $null)
            if (-not $waiting.AsyncWaitHandle.WaitOne(1500)) { return }
            $knock.EndConnect($waiting)
        } catch { return } finally { $knock.Close() }
    }
    [Maat.Wts]::IdleSeconds($(if ($local) { '' } else { $HostName }), $SessionIds)
}

# Reads every host pool: its user sessions and its session hosts. Your own session is
# marked "(you)": it can be messaged, but not shadowed, disconnected or signed out from here.
function Get-Data {
    $subscriptions = if ($SubscriptionId) { @($SubscriptionId) } else {
        @(Get-AzSubscription -TenantId (Get-AzContext).Tenant.Id -ErrorAction Stop |
            Where-Object { "$($_.State)" -eq 'Enabled' } | ForEach-Object { $_.Id })
    }
    $pools = @(); $sessions = @(); $hosts = @(); $failed = 0; $lastError = ''
    foreach ($subscription in $subscriptions) {
        try {
            foreach ($pool in @(Get-AzWvdHostPool -SubscriptionId $subscription -ErrorAction Stop)) {
                Write-Host "  host pool: $($pool.Name)"
                $resourceGroup = ($pool.Id -split '/')[4]
                $address = @{ SubscriptionId = $subscription; ResourceGroupName = $resourceGroup; HostPoolName = $pool.Name; ErrorAction = 'Stop' }
                $pools += $pool.Name
                $sessions += @(Get-AzWvdUserSession @address)
                $limit = if ("$($pool.HostPoolType)" -eq 'Personal') { 0 } else { [int]$pool.MaxSessionLimit }
                $hosts += @(Get-AzWvdSessionHost @address | ForEach-Object { ConvertTo-HostRow $_ $subscription $resourceGroup $pool.Name $limit })
            }
        } catch {
            $failed++
            $lastError = $_.Exception.Message
            Write-Warning "Subscription $subscription skipped: $lastError"
        }
    }
    if ($subscriptions.Count -gt 0 -and $failed -eq $subscriptions.Count) { throw "Could not read any subscription. $lastError" }

    Add-DisplayNames @($sessions | ForEach-Object { "$($_.UserPrincipalName)" })
    $rows = @($sessions | ForEach-Object { ConvertTo-Row $_ })
    $mySession = "$([Diagnostics.Process]::GetCurrentProcess().SessionId)"
    $mine = @($rows | Where-Object { ($_.Host -split '\.')[0] -eq $env:COMPUTERNAME -and $_.Session -eq $mySession })
    foreach ($row in $mine) { $row.IsMe = $true; $row.Name = "$($row.Name) (you)" }
    foreach ($sessionHost in $hosts) {
        $away = @($rows | Where-Object { $_.HostPool -eq $sessionHost.HostPool -and $_.Host -eq $sessionHost.Name -and $_.State -ne 'Active' }).Count
        if ($away) { $sessionHost.Users = "$($sessionHost.Users)  ($away disconnected)" }
    }
    # Idle time comes from the hosts themselves, one host at a time. A host that cannot be asked is noted and skipped.
    $idleMissing = @()
    if ($ShowIdleTime -and $rows.Count) {
        Write-Host '  idle times from the session hosts...'
        foreach ($group in @($rows | Group-Object Host)) {
            $members = @($group.Group)
            $idle = @(try { Get-HostIdleTimes $group.Name ([int[]]@($members | ForEach-Object { [int]$_.Session })) } catch { })
            if ($idle.Count -ne $members.Count -or @($idle | Where-Object { $_ -ge 0 }).Count -eq 0) { $idleMissing += $group.Name; continue }
            for ($i = 0; $i -lt $members.Count; $i++) {
                $members[$i].IdleSeconds = [double]$idle[$i]
                $members[$i].Idle = [string](Format-Idle $idle[$i])
            }
        }
    }
    @{
        Rows   = @($rows | Sort-Object Name, Host)
        Mine   = $(if ($mine) { $mine[0] } else { $null })
        Hosts  = @($hosts | Sort-Object HostPool, Name)
        Pools  = [string[]]@($pools | Sort-Object -Unique)
        IdleMissing = [string[]]@($idleMissing)
        Loaded = Get-Date
    }
}

function Set-ConsoleVisible([bool]$Visible) {
    if (-not ('Maat.Native' -as [type])) {
        Add-Type -Namespace Maat -Name Native -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
    }
    $show = if ($Visible) { 5 } else { 0 }
    [void][Maat.Native]::ShowWindow([Maat.Native]::GetConsoleWindow(), $show)
}

# ------------------------- actions on sessions and hosts -------------------------

function Start-Shadow($Row, [bool]$Control, [bool]$Consent) {
    $mstscArgs = @("/v:$($Row.Host)", "/shadow:$($Row.Session)")
    if ($Control) { $mstscArgs += '/control' }
    if (-not $Consent) { $mstscArgs += '/noConsentPrompt' }
    Write-Host "mstsc.exe $($mstscArgs -join ' ')" -ForegroundColor Cyan
    Start-Process -FilePath mstsc.exe -ArgumentList $mstscArgs
}

function Get-SessionAddress($Row) {
    @{
        SubscriptionId    = $Row.Subscription
        ResourceGroupName = $Row.ResourceGroup
        HostPoolName      = $Row.HostPool
        SessionHostName   = $Row.Host
    }
}

# The pop-up message Azure shows on the user's screen.
function Send-SessionMessage($Row, [string]$Title, [string]$Body) {
    $address = Get-SessionAddress $Row
    $null = Send-AzWvdUserSessionMessage @address -UserSessionId $Row.Session -MessageTitle $Title -MessageBody $Body -ErrorAction Stop
}

# Session numbers are reused: by the time you click, the same number on the same host can belong to
# someone who signed in a moment ago. This asks Azure who holds it right now and stops if that is
# no longer the person in the list. Returns the session as it is now.
function Get-SessionNow($Row) {
    $address = Get-SessionAddress $Row
    $now = ConvertTo-Row (Get-AzWvdUserSession @address -Id $Row.Session -ErrorAction Stop)
    if ($now.Owner -ne $Row.Owner) { throw 'that session now belongs to someone else, so it was left alone' }
    $now
}

function Stop-Session($Row, [bool]$Force) {
    $address = Get-SessionAddress $Row
    $null = Remove-AzWvdUserSession @address -Id $Row.Session -Force:$Force -Confirm:$false -ErrorAction Stop
}

# Disconnects without signing out: the user's apps keep running and they can reconnect.
function Disconnect-Session($Row) {
    $address = Get-SessionAddress $Row
    $null = Disconnect-AzWvdUserSession @address -Id $Row.Session -Confirm:$false -ErrorAction Stop
}

# Drain mode on = the host takes no new sign-ins. People already on it are not affected.
function Set-HostDrain($HostRow, [bool]$Drain) {
    $null = Update-AzWvdSessionHost -SubscriptionId $HostRow.Subscription -ResourceGroupName $HostRow.ResourceGroup `
        -HostPoolName $HostRow.HostPool -Name $HostRow.Name -AllowNewSession:(-not $Drain) -Confirm:$false -ErrorAction Stop
}

# ----------------------------- message templates -----------------------------

# The app runs as whichever account answered the admin prompt, but in the desktop session of the
# person who started it. This asks Windows who that person is. Returns DOMAIN\name, or nothing.
function Get-DesktopUser {
    if (-not ('Maat.Session' -as [type])) {
        Add-Type -Namespace Maat -Name Session -MemberDefinition @'
[DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool WTSQuerySessionInformationW(IntPtr server, int session, int infoClass, out IntPtr buffer, out int bytes);
[DllImport("wtsapi32.dll")] public static extern void WTSFreeMemory(IntPtr memory);
'@
    }
    $parts = foreach ($infoClass in 7, 5) {   # domain, then user name, of the session this process is in (-1)
        $buffer = [IntPtr]::Zero; $bytes = 0
        if (-not [Maat.Session]::WTSQuerySessionInformationW([IntPtr]::Zero, -1, $infoClass, [ref]$buffer, [ref]$bytes)) { return }
        try { [Runtime.InteropServices.Marshal]::PtrToStringUni($buffer) } finally { [Maat.Session]::WTSFreeMemory($buffer) }
    }
    if ($parts[0] -and $parts[1]) { "$($parts[0])\$($parts[1])" }
}

# The roaming AppData folder of the person at the desktop, so what they save follows their own
# profile and not the admin account's. Falls back to the running account's folder.
function Get-DesktopAppData {
    try {
        $user = Get-DesktopUser
        if ($user) {
            $sid = (New-Object System.Security.Principal.NTAccount $user).Translate([System.Security.Principal.SecurityIdentifier]).Value
            $key = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid"
            $folder = Join-Path (Get-ItemProperty -LiteralPath $key -ErrorAction Stop).ProfileImagePath 'AppData\Roaming'
            if (Test-Path -LiteralPath $folder) { return $folder }
        }
    } catch { }
    $env:APPDATA
}

function Get-TemplatePath {
    $path = Join-Path (Get-DesktopAppData) 'MAAT\AVD\templates.json'
    if (-not (Test-Path -LiteralPath $path)) {
        # Templates saved before this lived in the admin account's profile, some under the tool's
        # earlier names. They move across the first time.
        foreach ($earlier in 'MAAT\AVD', 'AVD-MAAT', 'AVD-Shadow') {
            $old = Join-Path $env:APPDATA "$earlier\templates.json"
            if (Test-Path -LiteralPath $old) {
                try {
                    $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force -ErrorAction Stop
                    Copy-Item -LiteralPath $old -Destination $path -ErrorAction Stop
                } catch { }
                break
            }
        }
    }
    $path
}

function Read-Templates {
    $path = Get-TemplatePath
    if (Test-Path -LiteralPath $path) {
        try {
            $saved = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            return @($saved | ForEach-Object { $_ } | Where-Object { $_.Name })
        } catch { }
    }
    @(
        [pscustomobject]@{ Name = 'Restart in 10 minutes'; Title = 'Scheduled restart'; Body = "This desktop will restart in 10 minutes for maintenance.`r`nPlease save your work and sign out now." }
        [pscustomobject]@{ Name = 'Maintenance tonight'; Title = 'Planned maintenance'; Body = "Maintenance is planned for tonight at 8:00 PM.`r`nPlease save your work and sign out before you leave." }
        [pscustomobject]@{ Name = 'Please sign out'; Title = 'Please sign out'; Body = "We need to apply an update to your session.`r`nPlease save your work and sign out, then sign back in after a few minutes." }
        [pscustomobject]@{ Name = 'Issue resolved'; Title = 'Service restored'; Body = "The issue reported earlier is resolved. You can carry on as normal.`r`nThank you for your patience." }
    )
}

function Save-Templates($Templates) {
    $path = Get-TemplatePath
    $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force -ErrorAction Stop
    $items = @($Templates | ForEach-Object { [pscustomobject]@{ Name = "$($_.Name)"; Title = "$($_.Title)"; Body = "$($_.Body)" } })
    Set-Content -LiteralPath $path -Value (ConvertTo-Json -InputObject $items) -Encoding UTF8 -ErrorAction Stop
}

# ------------------------------- the windows -------------------------------

$Styles = @'
    <Style x:Key="Primary" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="#2563EB"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="24,9"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.88"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.76"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Background" Value="#CBD5E1"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource Primary}">
      <Setter Property="Background" Value="#DC2626"/>
    </Style>
    <Style x:Key="Secondary" TargetType="ButtonBase">
      <Setter Property="Foreground" Value="#111827"/>
      <Setter Property="Padding" Value="16,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ButtonBase">
            <Border x:Name="Bd" Background="White" BorderBrush="#D1D5DB" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#F3F4F6"/></Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Foreground" Value="#9CA3AF"/>
                <Setter TargetName="Bd" Property="Background" Value="#F9FAFB"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="SecondaryDanger" TargetType="ButtonBase" BasedOn="{StaticResource Secondary}">
      <Setter Property="Foreground" Value="#B91C1C"/>
    </Style>
    <Style x:Key="Drop" TargetType="ToggleButton" BasedOn="{StaticResource Secondary}">
      <Style.Triggers>
        <!-- while the list is open a click on the button only closes it -->
        <Trigger Property="IsChecked" Value="True"><Setter Property="IsHitTestVisible" Value="False"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Tab" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#6B7280"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,26,0"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="Line" Background="Transparent" BorderBrush="Transparent" BorderThickness="0,0,0,2" Padding="2,0,2,9">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="#111827"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="#111827"/>
                <Setter TargetName="Line" Property="BorderBrush" Value="#2563EB"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Rail" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#9CA3AF"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Grid Background="Transparent">
              <Border x:Name="Mark" Width="3" HorizontalAlignment="Left" Margin="0,10,0,10" CornerRadius="0,2,2,0" Background="Transparent"/>
              <Border x:Name="Plate" Margin="10,2,10,2" Padding="0,10,0,9" CornerRadius="8" Background="Transparent">
                <StackPanel>
                  <TextBlock Text="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}" FontFamily="Segoe MDL2 Assets" FontSize="20" HorizontalAlignment="Center"/>
                  <TextBlock Text="{Binding Content, RelativeSource={RelativeSource TemplatedParent}}" Margin="0,6,0,0" FontSize="11" FontWeight="SemiBold" HorizontalAlignment="Center"/>
                </StackPanel>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="White"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="White"/>
                <Setter TargetName="Plate" Property="Background" Value="#1F2937"/>
                <Setter TargetName="Mark" Property="Background" Value="#3B82F6"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Field" TargetType="Border">
      <Setter Property="Background" Value="White"/>
      <Setter Property="BorderBrush" Value="#D1D5DB"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="6"/>
    </Style>
    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="#374151"/>
      <Setter Property="Margin" Value="0,0,0,6"/>
    </Style>
    <Style x:Key="CellText" TargetType="TextBlock">
      <Setter Property="TextTrimming" Value="CharacterEllipsis"/>
    </Style>
    <Style x:Key="Switch" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#111827"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="Ring" BorderThickness="2" BorderBrush="Transparent" CornerRadius="13" VerticalAlignment="Center">
                <Border x:Name="Track" Width="38" Height="22" CornerRadius="11" Background="#CBD5E1">
                  <Ellipse x:Name="Thumb" Width="16" Height="16" Fill="White" HorizontalAlignment="Left" Margin="3,0"/>
                </Border>
              </Border>
              <ContentPresenter Margin="8,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Track" Property="Background" Value="#94A3B8"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Track" Property="Background" Value="#2563EB"/>
                <Setter TargetName="Thumb" Property="HorizontalAlignment" Value="Right"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Ring" Property="BorderBrush" Value="#93C5FD"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- a thin bar: used for how full a session host is -->
    <Style x:Key="Meter" TargetType="ProgressBar">
      <Setter Property="Height" Value="6"/>
      <Setter Property="Foreground" Value="#2563EB"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" Background="#E5E7EB" CornerRadius="3"/>
              <Border x:Name="PART_Indicator" Background="{TemplateBinding Foreground}" CornerRadius="3" HorizontalAlignment="Left"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- a pill-shaped choice: used for the idle time limits -->
    <Style x:Key="Chip" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#111827"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="Bd" Background="White" BorderBrush="#D1D5DB" BorderThickness="1" CornerRadius="15" Padding="15,6">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#F3F4F6"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="White"/>
                <Setter TargetName="Bd" Property="Background" Value="#2563EB"/>
                <Setter TargetName="Bd" Property="BorderBrush" Value="#2563EB"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- a list row with a tick box: used by the host pool filter -->
    <Style x:Key="TickItem" TargetType="ListBoxItem">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="Bd" Background="Transparent" CornerRadius="6" Padding="9,7">
              <StackPanel Orientation="Horizontal">
                <Border x:Name="Box" Width="16" Height="16" CornerRadius="4" BorderThickness="1.5" BorderBrush="#9CA3AF" Background="White" VerticalAlignment="Center">
                  <Path Data="M2.5,6.5 L5.5,9.5 L10.5,3.5" Stroke="White" StrokeThickness="2"/>
                </Border>
                <ContentPresenter Margin="10,0,6,0" VerticalAlignment="Center"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#F3F4F6"/></Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="Box" Property="Background" Value="#2563EB"/>
                <Setter TargetName="Box" Property="BorderBrush" Value="#2563EB"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- a plain list row that highlights when chosen: used by the message templates -->
    <Style x:Key="PickItem" TargetType="ListBoxItem">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="Bd" Background="Transparent" CornerRadius="6" Padding="10,8" Margin="0,0,0,2">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#F3F4F6"/></Trigger>
              <Trigger Property="IsSelected" Value="True"><Setter TargetName="Bd" Property="Background" Value="#DBEAFE"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="GridHeader" TargetType="DataGridColumnHeader">
      <Setter Property="Background" Value="#F9FAFB"/>
      <Setter Property="Foreground" Value="#6B7280"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="12,10"/>
      <Setter Property="BorderBrush" Value="#E5E7EB"/>
      <Setter Property="BorderThickness" Value="0,0,0,1"/>
    </Style>
    <Style x:Key="GridCell" TargetType="DataGridCell">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="DataGridCell">
            <Border Padding="12,0" Background="Transparent">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsSelected" Value="True">
          <Setter Property="Foreground" Value="#111827"/>
          <Setter Property="Background" Value="Transparent"/>
          <Setter Property="BorderBrush" Value="Transparent"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Sheet" TargetType="DataGrid">
      <Setter Property="AutoGenerateColumns" Value="False"/>
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="SelectionUnit" Value="FullRow"/>
      <Setter Property="HeadersVisibility" Value="Column"/>
      <Setter Property="GridLinesVisibility" Value="None"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="RowHeight" Value="36"/>
      <Setter Property="CanUserResizeRows" Value="False"/>
      <Setter Property="CanUserReorderColumns" Value="False"/>
      <Setter Property="HorizontalScrollBarVisibility" Value="Auto"/>
      <Setter Property="VerticalScrollBarVisibility" Value="Auto"/>
      <Setter Property="Margin" Value="1"/>
      <Setter Property="ColumnHeaderStyle" Value="{StaticResource GridHeader}"/>
      <Setter Property="CellStyle" Value="{StaticResource GridCell}"/>
    </Style>
'@

# Builds a window from XAML that uses the shared styles, and returns it with its named parts.
function New-StyledWindow([string]$Xaml, [string[]]$Names) {
    $window = [System.Windows.Markup.XamlReader]::Parse($Xaml.Replace('<!--STYLES-->', $Styles))
    $parts = @{ Window = $window }
    foreach ($name in $Names) { $parts[$name] = $window.FindName($name) }
    $owner = @($State.Owners + $State.Window | Where-Object { $_ -and $_.IsVisible }) | Select-Object -First 1
    if ($owner -and $owner -ne $window) { $window.Owner = $owner }
    $parts
}

# Shows a sub-window and waits for it. While one is open, the list is left alone.
function Show-Modal($Window) {
    $State.Modals++
    $State.Owners = @($Window) + $State.Owners
    try { [bool]$Window.ShowDialog() }
    finally {
        $State.Modals--
        $State.Owners = @($State.Owners | Where-Object { $_ -ne $Window })
    }
}

function Get-Ancestor($Element, [type[]]$Types) {
    while ($Element) {
        foreach ($type in $Types) { if ($Element -is $type) { return $Element } }
        $Element = if ($Element -is [System.Windows.Media.Visual]) { [System.Windows.Media.VisualTreeHelper]::GetParent($Element) } else { $Element.Parent }
    }
}

function Get-Descendant($Element, [type]$Type) {
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($Element)
    while ($queue.Count) {
        $current = $queue.Dequeue()
        if ($current -is $Type) { return $current }
        for ($i = 0; $i -lt [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($current); $i++) {
            $queue.Enqueue([System.Windows.Media.VisualTreeHelper]::GetChild($current, $i))
        }
    }
}

function Set-Hint([string]$Text, [switch]$Problem) {
    foreach ($line in $State.Ui.Hint, $State.Ui.HostHint) {
        $line.Text = $Text
        $line.Foreground = if ($Problem) { '#B91C1C' } else { '#6B7280' }
    }
}

# Swaps a grid's rows for fresh ones without losing what is ticked, the sort order or the scroll position.
function Set-GridItems($Grid, $Items) {
    $Items = @($Items)
    $ticked = @($Grid.SelectedItems | ForEach-Object { $_.Key })
    $sorts = @($Grid.Items.SortDescriptions)
    $arrows = @{}
    foreach ($column in $Grid.Columns) { if ($null -ne $column.SortDirection) { $arrows[$column.DisplayIndex] = $column.SortDirection } }
    $viewer = if ($Grid.IsLoaded) { Get-Descendant $Grid ([System.Windows.Controls.ScrollViewer]) }
    $offset = if ($viewer) { $viewer.VerticalOffset } else { 0 }

    $wasQuiet = $State.Quiet
    $State.Quiet = $true
    $Grid.ItemsSource = $Items
    foreach ($sort in $sorts) { $Grid.Items.SortDescriptions.Add($sort) }
    foreach ($column in $Grid.Columns) { if ($arrows.ContainsKey($column.DisplayIndex)) { $column.SortDirection = $arrows[$column.DisplayIndex] } }
    foreach ($item in $Items) { if ($ticked -contains $item.Key) { [void]$Grid.SelectedItems.Add($item) } }
    if ($viewer -and $offset) { $viewer.ScrollToVerticalOffset($offset) }
    $State.Quiet = $wasQuiet
}

function Get-SelectedRows { @($State.Ui.List.SelectedItems) }
function Get-ShownRows { @($State.Ui.List.ItemsSource) }

# Turns buttons on and off to match what is selected.
function Update-Selection {
    $ui = $State.Ui
    $selected = @(Get-SelectedRows)
    $active = @($selected | Where-Object { $_.State -eq 'Active' })
    $others = @($selected | Where-Object { -not $_.IsMe })          # everyone ticked except yourself
    $othersActive = @($others | Where-Object { $_.State -eq 'Active' })
    $shown = @(Get-ShownRows)
    $away = @($shown | Where-Object { $_.State -ne 'Active' })
    $idle = -not $State.Busy

    $ui.Shadow.IsEnabled = $idle -and $selected.Count -eq 1 -and $othersActive.Count -eq 1
    $ui.Message.IsEnabled = $idle -and $active.Count -ge 1
    $ui.Disconnect.IsEnabled = $idle -and $othersActive.Count -ge 1
    $ui.SignOut.IsEnabled = $idle -and $others.Count -ge 1
    $ui.ForceSignOut.IsEnabled = $idle -and $others.Count -ge 1
    $ui.MessageAll.IsEnabled = $idle -and ($shown.Count - $away.Count) -ge 1
    $ui.SignOutAway.IsEnabled = $idle -and $away.Count -ge 1
    $ui.SignOutAway.Content = if ($away.Count) { "Sign out disconnected ($($away.Count))" } else { 'Sign out disconnected' }
    $ui.SignOutIdle.IsEnabled = $idle -and @($shown | Where-Object { -not $_.IsMe -and $_.IdleSeconds -ge 0 }).Count -ge 1
    $ui.Refresh.IsEnabled = $idle -and -not $State.Refreshing

    $all = $shown.Count -gt 0 -and $selected.Count -eq $shown.Count
    $ui.AllBox.Background = if ($all) { '#2563EB' } else { 'White' }
    $ui.AllBox.BorderBrush = if ($all) { '#2563EB' } else { '#9CA3AF' }
    $ui.Selected.Text = if ($selected.Count -eq 0) { 'Tick the boxes, or Ctrl-click, to pick several users' }
        elseif ($selected.Count -gt 1) { "$($selected.Count) users selected" }
        elseif ($selected[0].IsMe) { "1 user selected: $($selected[0].Name). You can message yourself, but not shadow, disconnect or sign out your own session here." }
        elseif ($active.Count -eq 1) { "1 user selected: $($selected[0].Name)" }
        else { "1 user selected: $($selected[0].Name) ($("$($selected[0].State)".ToLower()): can be signed out, not shadowed or messaged)" }
}

function Get-PoolFilter { @($State.Ui.PoolList.SelectedItems) }

# Redraws both tabs from what was last read, applying the host pool filter and the search box.
function Update-View([switch]$FromSearch) {
    $ui = $State.Ui
    $pools = @(Get-PoolFilter)
    $text = $ui.Search.Text.Trim()
    $ui.SearchHint.Visibility = if ($ui.Search.Text) { 'Collapsed' } else { 'Visible' }

    $inPools = @($State.Rows | Where-Object { $pools -contains $_.HostPool })
    $shown = @($inPools | Where-Object {
        -not $text -or
        "$($_.Name)".IndexOf($text, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
        "$($_.Username)".IndexOf($text, [StringComparison]::OrdinalIgnoreCase) -ge 0
    })
    $hosts = @($State.Hosts | Where-Object { $pools -contains $_.HostPool })
    Set-GridItems $ui.List $shown
    Set-GridItems $ui.HostList $hosts
    if ($FromSearch -and $text -and $shown.Count -gt 0 -and $ui.List.SelectedItems.Count -eq 0) { $ui.List.SelectedIndex = 0 }

    $ui.UsersTab.Content = if ($text) { "Users  $($shown.Count) of $($inPools.Count)" } else { "Users  $($inPools.Count)" }
    $ui.HostsTab.Content = "Session hosts  $($hosts.Count)"
    $ui.MessageAll.Content = if ($text) { 'Message all shown' } else { 'Message all' }
    $ui.PoolText.Text = if ($pools.Count -eq $State.Pools.Count) { 'All host pools' }
        elseif ($pools.Count -eq 1) { "$($pools[0])" }
        elseif ($pools.Count -eq 0) { 'No host pools' }
        else { "$($pools.Count) of $($State.Pools.Count) host pools" }
    $draining = @($hosts | Where-Object { $_.Drain }).Count
    $down = @($hosts | Where-Object { $_.Status -ne 'Available' }).Count
    $limited = @($hosts | Where-Object { $_.Limit -gt 0 })
    $inUse = if ($limited) { ", $(($limited | Measure-Object Sessions -Sum).Sum) of $(($limited | Measure-Object Limit -Sum).Sum) sessions in use" }
    $ui.HostSummary.Text = "$($hosts.Count) session host(s)" + $inUse + $(if ($draining) { ", $draining in drain mode" }) + $(if ($down) { ", $down not available" })

    $dot = [char]0x00B7
    if ($State.RefreshProblem) {
        $ui.Summary.Text = "Auto-refresh paused: $($State.RefreshProblem) Press Refresh."
        $ui.Summary.Foreground = '#B91C1C'
    } else {
        $every = if ($AutoRefreshSeconds -gt 0) { " $dot refreshes every $AutoRefreshSeconds s" } else { '' }
        $noIdle = if ($State.IdleMissing.Count) { " $dot no idle time from $($State.IdleMissing.Count) host(s)" } else { '' }
        $ui.Summary.Text = $(if ($State.Refreshing) { 'Refreshing...' } else { "Read at $($State.Loaded.ToString('T'))" }) + $every + $noIdle
        $ui.Summary.Foreground = '#6B7280'
    }
    Update-Selection
}

function Set-Busy([bool]$Busy) {
    $State.Busy = $Busy
    $State.Window.Cursor = if ($Busy) { [System.Windows.Input.Cursors]::Wait } else { $null }
    Update-Selection
}

# Takes freshly read data into the window. New host pools start ticked while everything was ticked.
function Set-Data($Data) {
    $State.Rows = @($Data.Rows); $State.Hosts = @($Data.Hosts); $State.Mine = $Data.Mine; $State.Loaded = $Data.Loaded
    $State.IdleMissing = @($Data.IdleMissing | Where-Object { $_ })
    # Azure can report the old drain state for a minute or so after a change: keep showing what was just set.
    foreach ($hostRow in $State.Hosts) {
        $recent = $State.DrainSet[$hostRow.Key]
        if ($recent -and $recent.Until -gt (Get-Date)) { $hostRow.Drain = $recent.Drain } elseif ($recent) { $State.DrainSet.Remove($hostRow.Key) }
    }
    $list = $State.Ui.PoolList
    $pools = [string[]]@($Data.Pools)   # plain strings, so the list can match them when ticking
    if (($State.Pools -join '|') -ne ($pools -join '|') -or $list.Items.Count -ne $pools.Count) {
        $ticked = @($list.SelectedItems)
        $hadAll = $list.Items.Count -eq 0 -or $ticked.Count -eq $list.Items.Count
        $State.Quiet = $true
        $list.ItemsSource = $pools
        foreach ($pool in $pools) { if ($hadAll -or $ticked -contains $pool) { [void]$list.SelectedItems.Add($pool) } }
        $State.Quiet = $false
    }
    $State.Pools = $pools
}

# ---------------------------- refreshing the lists ----------------------------

# A second PowerShell engine in the same process reads Azure, so the window never freezes while it does.
function Start-Reader {
    $reader = [runspacefactory]::CreateRunspace()
    $reader.Open()
    foreach ($name in 'TenantId', 'SubscriptionId', 'NameCache', 'ShowIdleTime') {
        $reader.SessionStateProxy.SetVariable($name, (Get-Variable -Name $name -ValueOnly))
    }
    $code = ($ReaderFunctions | ForEach-Object { (Get-Command -Name $_ -CommandType Function).ScriptBlock.Ast.Extent.Text }) -join "`n"
    $setup = [powershell]::Create()
    $setup.Runspace = $reader
    $null = $setup.AddScript($code).Invoke()
    $setup.Dispose()
    $State.Worker = $reader
}

function Start-Refresh {
    if ($State.Refreshing) { $State.RefreshAgain = $true; return }
    if ($State.BackgroundBroken -or -not $State.Worker) { Invoke-ForegroundRefresh; return }
    $State.RefreshStarted = Get-Date
    $State.Refreshing = [powershell]::Create()
    $State.Refreshing.Runspace = $State.Worker
    $null = $State.Refreshing.AddScript('Get-Data')
    $State.RefreshHandle = $State.Refreshing.BeginInvoke()
    Update-View
}

# Picks up a finished background read. Waits while an action is running or a sub-window is open.
function Complete-Refresh {
    if (-not $State.Refreshing -or -not $State.RefreshHandle.IsCompleted) { return }
    if ($State.Busy -or $State.Modals -gt 0) { return }
    $reader = $State.Refreshing
    $State.Refreshing = $null
    try {
        $data = @($reader.EndInvoke($State.RefreshHandle)) | Select-Object -Last 1
        if (-not $data) { throw $(if ($reader.Streams.Error.Count) { $reader.Streams.Error[0].Exception } else { 'nothing came back' }) }
        Set-Data $data
        $State.RefreshProblem = $null
    } catch {
        # The background reader could not reach Azure: read in this engine from now on.
        $State.BackgroundBroken = $true
        $State.RefreshProblem = "$($_.Exception.Message)"
    } finally {
        $reader.Dispose()
    }
    Update-View
    if ($State.RefreshProblem -and $State.BackgroundBroken) { Invoke-ForegroundRefresh -Silent }
    elseif ($State.RefreshAgain) { $State.RefreshAgain = $false; Start-Refresh }
}

# Reads in the window's own engine. Slower to the touch, but it can ask you to sign in again.
function Invoke-ForegroundRefresh([switch]$Silent) {
    if ($State.Busy) { return }
    $State.RefreshStarted = Get-Date
    Set-Busy $true
    $null = & $State.Pump
    try {
        $data = try { Get-Data } catch {
            if ($Silent) { throw }
            Set-ConsoleVisible $true
            Connect-Azure -Force
            Set-ConsoleVisible $false
            Get-Data
        }
        Set-Data $data
        $State.RefreshProblem = $null
    } catch {
        $State.RefreshProblem = "$($_.Exception.Message)"
    }
    Set-Busy $false
    Update-View
}

# Runs twice a second: picks up finished reads and starts the next automatic one when due.
function Invoke-Tick {
    Complete-Refresh
    if ($AutoRefreshSeconds -le 0 -or $State.Refreshing -or $State.Busy -or $State.Modals -gt 0 -or $State.RefreshProblem) { return }
    if (((Get-Date) - $State.RefreshStarted).TotalSeconds -ge $AutoRefreshSeconds) {
        if ($State.BackgroundBroken) { Invoke-ForegroundRefresh -Silent } else { Start-Refresh }
    }
}

function Invoke-Refresh {
    if ($State.Busy) { return }
    if ($State.RefreshProblem -or $State.BackgroundBroken) { Invoke-ForegroundRefresh } else { Start-Refresh }
}

# ------------------------------ what buttons do ------------------------------

function Invoke-Shadow {
    $selected = @(Get-SelectedRows)
    if ($State.Busy -or $selected.Count -ne 1 -or $selected[0].State -ne 'Active' -or $selected[0].IsMe) { return }
    $row = $selected[0]
    $control = [bool]$State.Ui.Control.IsChecked
    $consent = [bool]$State.Ui.Consent.IsChecked
    try {
        Start-Shadow $row $control $consent
        $mode = if ($control) { 'control' } else { 'view only' }
        $asked = if ($consent) { 'asks first' } else { 'no prompt' }
        Set-Hint "Shadowing $($row.Name) ($mode, $asked)"
    } catch {
        Set-Hint "Could not start the shadow session: $($_.Exception.Message)" -Problem
    }
}

# Runs one action per session. A failure on one never stops the rest: it is noted and the loop
# carries on, which matters for bulk messages where Azure rejects sessions that just disconnected.
function Invoke-OnRows($Rows, [string]$Doing, [scriptblock]$Action) {
    $Rows = @($Rows)
    Set-Busy $true
    $failed = @()
    $number = 0
    foreach ($row in $Rows) {
        $number++
        $null = & $State.Pump "$Doing $number of $($Rows.Count): $($row.Name)..."
        try { $null = & $Action $row } catch { $failed += "$($row.Name): $($_.Exception.Message)" }
    }
    Set-Busy $false
    $failed
}

function Show-Result([string]$Done, [int]$Total, $Failed) {
    $failed = @($Failed | Where-Object { $_ })
    if ($failed.Count -eq 0) { Set-Hint "$Done $Total of $Total."; return }
    Set-Hint "$Done $($Total - $failed.Count) of $Total. $($failed.Count) failed." -Problem
    $null = Show-Dialog -Heading "$($failed.Count) of $Total failed" -Text 'These were not done. Everyone else went through.' -Items $failed -Ok 'Close' -NoCancel
}

# A small question window. With -Ask it also has a text box (read it from $State.Dialog.Answer).
# -Careful makes No the answer Enter gives. -Require keeps Yes switched off until that text is typed.
function New-DialogWindow([string]$Heading, [string]$Text, [string[]]$Items, [string]$Ok = 'OK', [string]$Cancel = 'Cancel',
                          [switch]$Danger, [switch]$NoCancel, [string]$Ask, [switch]$Careful, [string]$Require) {
    $d = New-StyledWindow @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="MAAT" Width="500" SizeToContent="Height" ResizeMode="NoResize" ShowInTaskbar="False"
        WindowStartupLocation="CenterOwner" Background="#F3F4F6" FontFamily="Segoe UI" FontSize="13"
        UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
<!--STYLES-->
  </Window.Resources>
  <StackPanel Margin="24,20,24,20">
    <TextBlock x:Name="Heading" FontSize="18" FontWeight="SemiBold" Foreground="#111827" TextWrapping="Wrap"/>
    <TextBlock x:Name="Text" Margin="0,8,0,0" Foreground="#374151" TextWrapping="Wrap"/>
    <Border x:Name="ItemsBox" Style="{StaticResource Field}" Margin="0,14,0,0" MaxHeight="190">
      <ScrollViewer VerticalScrollBarVisibility="Auto">
        <TextBlock x:Name="Items" Margin="12,8" Foreground="#111827" TextWrapping="Wrap" LineHeight="21"/>
      </ScrollViewer>
    </Border>
    <TextBlock x:Name="AskLabel" Margin="0,16,0,0" FontWeight="SemiBold" Foreground="#111827" Visibility="Collapsed"/>
    <Border x:Name="AnswerBox" Style="{StaticResource Field}" Margin="0,14,0,0">
      <TextBox x:Name="Answer" BorderThickness="0" Background="Transparent" Padding="10,8" MaxLength="60" Foreground="#111827"/>
    </Border>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,20,0,0">
      <Button x:Name="Cancel" Content="Cancel" Style="{StaticResource Secondary}" IsCancel="True"/>
      <Button x:Name="Ok" Style="{StaticResource Primary}" Margin="10,0,0,0" IsDefault="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@ 'Heading', 'Text', 'ItemsBox', 'Items', 'AskLabel', 'AnswerBox', 'Answer', 'Cancel', 'Ok'
    $d.Heading.Text = $Heading
    $d.Text.Text = $Text
    $d.Items.Text = @($Items) -join "`n"
    if (-not $Items) { $d.ItemsBox.Visibility = 'Collapsed' }
    if ($PSBoundParameters.ContainsKey('Ask')) { $d.Answer.Text = $Ask } else { $d.AnswerBox.Visibility = 'Collapsed' }
    $d.Ok.Content = $Ok
    $d.Cancel.Content = $Cancel
    if ($Danger) { $d.Ok.Style = $d.Window.FindResource('Danger') }
    if ($NoCancel) { $d.Cancel.Visibility = 'Collapsed'; $d.Ok.IsCancel = $true }
    $d.Careful = [bool]$Careful
    $d.Require = $Require
    if ($Careful) { $d.Ok.IsDefault = $false; $d.Cancel.IsDefault = $true }
    if ($Require) {
        $d.AskLabel.Text = "Type $Require to confirm"
        $d.AskLabel.Visibility = 'Visible'
        $d.AnswerBox.Visibility = 'Visible'
        $d.AnswerBox.Margin = New-Object System.Windows.Thickness 0, 6, 0, 0
        $d.Answer.Text = ''
        $d.Ok.IsEnabled = $false
        $d.Answer.Add_TextChanged({
            $x = $State.Dialog
            $typed = $x.Answer.Text.Trim() -eq $x.Require
            $x.Ok.IsEnabled = $typed
            if ($x.Careful) { $x.Ok.IsDefault = $typed; $x.Cancel.IsDefault = -not $typed }   # Enter means Yes only once it is typed
        })
    }
    $State.Dialog = $d
    $d.Ok.Add_Click({ $State.Dialog.Window.DialogResult = $true })
    $d.Window.Add_Loaded({
        $x = $State.Dialog
        if ($x.AnswerBox.Visibility -eq 'Visible') { [void]$x.Answer.Focus(); $x.Answer.SelectAll() }
        elseif ($x.Careful) { [void]$x.Cancel.Focus() }
    })
    $d
}

function Show-Dialog([string]$Heading, [string]$Text, [string[]]$Items, [string]$Ok = 'OK', [string]$Cancel = 'Cancel',
                     [switch]$Danger, [switch]$NoCancel, [string]$Ask, [switch]$Careful, [string]$Require) {
    $d = New-DialogWindow @PSBoundParameters
    Show-Modal $d.Window
}

# The last step before anything is done to other people's sessions. It names everyone it will touch
# and waits for a deliberate Yes: Enter and Esc both mean No. A sign-out of $ConfirmByTypingFrom people
# or more, or of everyone at once, also wants the number typed.
function Confirm-Action([string]$Doing, $Rows, [string]$Text, [string]$Yes = $Doing, [switch]$Danger, [switch]$SignOut) {
    $rows = @($Rows)
    if ($rows.Count -eq 0) { return $false }
    $others = @($State.Rows | Where-Object { -not $_.IsMe }).Count
    $everyone = $SignOut -and $rows.Count -gt 1 -and $rows.Count -ge $others
    $people = if ($rows.Count -eq 1) { $rows[0].Name } elseif ($everyone) { "ALL $($rows.Count) users" } else { "$($rows.Count) users" }
    $ask = @{
        Heading = "You are about to $Doing $people"
        Text    = $Text
        Items   = Get-NameList $rows
        Ok      = "Yes, $Yes"
        Cancel  = 'No, go back'
        Careful = $true
        Danger  = [bool]$Danger
    }
    if ($SignOut -and $ConfirmByTypingFrom -gt 0 -and ($everyone -or $rows.Count -ge $ConfirmByTypingFrom)) { $ask.Require = "$($rows.Count)" }
    [bool](Show-Dialog @ask)
}

# ------------------------------ the message editor ------------------------------

function Update-TemplateList([string]$Select) {
    $c = $State.Composer
    $c.Templates.ItemsSource = @($State.Templates)
    if ($Select) { $c.Templates.SelectedItem = $State.Templates | Where-Object { $_.Name -eq $Select } | Select-Object -First 1 }
    $c.DeleteTemplate.IsEnabled = [bool]$c.Templates.SelectedItem
}

function Update-Composer {
    $c = $State.Composer
    $ready = [bool]$c.Body.Text.Trim()
    $c.Send.IsEnabled = $ready
    $c.Preview.IsEnabled = $ready
    $c.SaveTemplate.IsEnabled = $ready
    $c.DeleteTemplate.IsEnabled = [bool]$c.Templates.SelectedItem
}

function Save-CurrentTemplate {
    $c = $State.Composer
    $suggested = if ($c.Templates.SelectedItem) { $c.Templates.SelectedItem.Name } else { $c.Title.Text }
    if (-not (Show-Dialog -Heading 'Save as a template' -Text 'Give it a name. Using an existing name replaces that template.' -Ok 'Save' -Ask $suggested)) { return }
    $name = $State.Dialog.Answer.Text.Trim()
    if (-not $name) { return }
    $template = [pscustomobject]@{ Name = $name; Title = $c.Title.Text; Body = $c.Body.Text }
    $State.Templates = @($State.Templates | Where-Object { $_.Name -ne $name }) + $template
    try { Save-Templates $State.Templates; $c.Note.Text = "Template '$name' saved." }
    catch { $c.Note.Text = "Could not save the template: $($_.Exception.Message)" }
    Update-TemplateList $name
}

function Remove-CurrentTemplate {
    $c = $State.Composer
    $template = $c.Templates.SelectedItem
    if (-not $template) { return }
    if (-not (Show-Dialog -Heading "Delete the template '$($template.Name)'?" -Text 'The message you are writing is not changed.' -Ok 'Delete' -Danger)) { return }
    $State.Templates = @($State.Templates | Where-Object { $_.Name -ne $template.Name })
    try { Save-Templates $State.Templates; $c.Note.Text = "Template '$($template.Name)' deleted." }
    catch { $c.Note.Text = "Could not save the change: $($_.Exception.Message)" }
    Update-TemplateList
}

# Sends the message to your own session through Azure, so you see exactly what users see.
# Away from a session host it shows a full-screen stand-in drawn to resemble it.
function Show-MessagePreview {
    $c = $State.Composer
    if ($State.Mine) {
        try {
            Send-SessionMessage $State.Mine $c.Title.Text $c.Body.Text
            $c.Note.Text = 'Sent to your own session only. It appears on your screen in a few seconds, exactly as users will see it.'
            return
        } catch { }
    }
    $banner = New-BannerWindow $c.Title.Text $c.Body.Text
    $null = Show-Modal $banner.Window
    $c.Note.Text = 'That was a stand-in drawn to resemble the Windows message banner. Run this from a session host in the pool and Preview sends you the real one.'
}

# A full-screen stand-in for the Windows session message: dimmed screen, blue band, OK to dismiss.
function New-BannerWindow([string]$Title, [string]$Body) {
    $b = New-StyledWindow @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="MAAT" WindowStyle="None" AllowsTransparency="True" Background="#B3000000" WindowState="Maximized"
        Topmost="True" ShowInTaskbar="False" FontFamily="Segoe UI" FontSize="15">
  <Border VerticalAlignment="Center" Background="#0078D4" Padding="40,26,40,30">
    <StackPanel MaxWidth="860">
      <TextBlock x:Name="Heading" FontSize="26" FontWeight="Light" Foreground="White" TextWrapping="Wrap"/>
      <TextBlock x:Name="Text" Margin="0,12,0,24" Foreground="White" TextWrapping="Wrap"/>
      <Button x:Name="Ok" Content="OK" HorizontalAlignment="Right" IsDefault="True" IsCancel="True" Foreground="White" Cursor="Hand">
        <Button.Template>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" BorderBrush="White" BorderThickness="2" Background="Transparent" Padding="46,6">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#33FFFFFF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Button.Template>
      </Button>
    </StackPanel>
  </Border>
</Window>
'@ 'Heading', 'Text', 'Ok'
    $b.Heading.Text = $Title
    $b.Text.Text = $Body
    $b
}

function New-ComposerWindow([string]$To, $Recipients) {
    $c = New-StyledWindow @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="MAAT" Width="900" SizeToContent="Height" ResizeMode="NoResize" ShowInTaskbar="False"
        WindowStartupLocation="CenterOwner" Background="#F3F4F6" FontFamily="Segoe UI" FontSize="13"
        UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
<!--STYLES-->
  </Window.Resources>
  <Grid Margin="24,20,24,20">
    <Grid.ColumnDefinitions>
      <ColumnDefinition Width="250"/>
      <ColumnDefinition Width="22"/>
      <ColumnDefinition Width="*"/>
    </Grid.ColumnDefinitions>

    <DockPanel>
      <TextBlock DockPanel.Dock="Top" Text="Templates" FontSize="18" FontWeight="SemiBold" Foreground="#111827"/>
      <TextBlock DockPanel.Dock="Top" Text="Pick one to start from." Margin="0,6,0,14" Foreground="#6B7280"/>
      <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" Margin="0,12,0,0">
        <Button x:Name="SaveTemplate" Content="Save as template" Style="{StaticResource Secondary}" Padding="12,8" IsEnabled="False" ToolTip="Keep the message on the right as a template"/>
        <Button x:Name="DeleteTemplate" Content="Delete" Style="{StaticResource SecondaryDanger}" Padding="12,8" Margin="8,0,0,0" IsEnabled="False"/>
      </StackPanel>
      <Border Style="{StaticResource Field}" Padding="6">
        <ListBox x:Name="Templates" BorderThickness="0" Background="Transparent" ItemContainerStyle="{StaticResource PickItem}"
                 ScrollViewer.HorizontalScrollBarVisibility="Disabled">
          <ListBox.ItemTemplate>
            <DataTemplate>
              <StackPanel>
                <TextBlock Text="{Binding Name}" FontWeight="SemiBold" Foreground="#111827" TextTrimming="CharacterEllipsis"/>
                <TextBlock Text="{Binding Body}" Margin="0,2,0,0" FontSize="12" Foreground="#6B7280" TextTrimming="CharacterEllipsis" MaxHeight="17"/>
              </StackPanel>
            </DataTemplate>
          </ListBox.ItemTemplate>
        </ListBox>
      </Border>
    </DockPanel>

    <StackPanel Grid.Column="2">
      <TextBlock Text="Send a message" FontSize="18" FontWeight="SemiBold" Foreground="#111827"/>
      <TextBlock x:Name="To" Margin="0,6,0,14" Foreground="#6B7280" TextWrapping="Wrap"/>
      <TextBlock Text="Title" Style="{StaticResource Label}"/>
      <Border Style="{StaticResource Field}">
        <TextBox x:Name="Title" BorderThickness="0" Background="Transparent" Padding="10,8" MaxLength="120" Foreground="#111827"/>
      </Border>
      <TextBlock Text="Message" Style="{StaticResource Label}" Margin="0,14,0,6"/>
      <Border Style="{StaticResource Field}">
        <TextBox x:Name="Body" BorderThickness="0" Background="Transparent" Padding="10,8" Height="96" AcceptsReturn="True"
                 TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" MaxLength="1000" Foreground="#111827"/>
      </Border>
      <TextBlock Text="How it will look (approximate)" Style="{StaticResource Label}" Margin="0,14,0,6"/>
      <Border Background="#1F2937" CornerRadius="8" MinHeight="150">
        <!-- Windows dims the screen and shows the message on a blue band across it; nothing else works until OK is pressed -->
        <Border VerticalAlignment="Center" Margin="0,20" Background="#0078D4" Padding="26,14,26,16">
          <StackPanel>
            <TextBlock Text="{Binding Text, ElementName=Title}" FontSize="17" FontWeight="Light" Foreground="White" TextTrimming="CharacterEllipsis"/>
            <TextBlock Text="{Binding Text, ElementName=Body}" Margin="0,6,0,12" Foreground="White" TextWrapping="Wrap" MinHeight="18" MaxHeight="90"/>
            <Border HorizontalAlignment="Right" BorderBrush="White" BorderThickness="2" Padding="30,3">
              <TextBlock Text="OK" Foreground="White"/>
            </Border>
          </StackPanel>
        </Border>
      </Border>
      <TextBlock x:Name="Note" Margin="0,10,0,0" Foreground="#6B7280" TextWrapping="Wrap" MinHeight="34"/>
      <Grid Margin="0,6,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Button x:Name="Preview" Content="Preview on my screen" Style="{StaticResource Secondary}" IsEnabled="False" ToolTip="Send it to yourself only, to see the real thing"/>
        <Button x:Name="Cancel" Grid.Column="2" Content="Cancel" Style="{StaticResource Secondary}" IsCancel="True"/>
        <Button x:Name="Send" Grid.Column="3" Content="Send" Style="{StaticResource Primary}" Margin="10,0,0,0" IsEnabled="False"/>
      </Grid>
    </StackPanel>
  </Grid>
</Window>
'@ 'Templates', 'SaveTemplate', 'DeleteTemplate', 'To', 'Title', 'Body', 'Note', 'Preview', 'Cancel', 'Send'
    $c.To.Text = $To
    $c.Recipients = @($Recipients)
    $c.Title.Text = $DefaultMessageTitle
    $State.Composer = $c
    $State.Templates = @(Read-Templates)
    Update-TemplateList
    $c.Templates.Add_SelectionChanged({
        $template = $State.Composer.Templates.SelectedItem
        if ($template) { $State.Composer.Title.Text = "$($template.Title)"; $State.Composer.Body.Text = "$($template.Body)" }
        Update-Composer
    })
    $c.Body.Add_TextChanged({ Update-Composer })
    $c.SaveTemplate.Add_Click({ Save-CurrentTemplate })
    $c.DeleteTemplate.Add_Click({ Remove-CurrentTemplate })
    $c.Preview.Add_Click({ Show-MessagePreview })
    $c.Send.Add_Click({ if (Confirm-Send) { $State.Composer.Window.DialogResult = $true } })
    $c.Window.Add_Loaded({ [void]$State.Composer.Body.Focus() })
    $c
}

function Confirm-Send {
    $c = $State.Composer
    Confirm-Action 'send this message to' $c.Recipients "'$($c.Title.Text.Trim())' pops up on their screens and stays there until they press OK." -Yes 'send'
}

function Show-Composer([string]$To, $Recipients) {
    $c = New-ComposerWindow $To $Recipients
    if (Show-Modal $c.Window) { @{ Title = $c.Title.Text; Body = $c.Body.Text } }
}

function Get-NameList($Rows) { @($Rows | ForEach-Object { "$($_.Name)  ($($_.Host))" }) }

function Invoke-Message($Rows, [string]$Audience) {
    if ($State.Busy) { return }
    $active = @($Rows | Where-Object { $_.State -eq 'Active' })
    if ($active.Count -eq 0) { Set-Hint 'Nobody there has an active session to show a message on.'; return }
    $who = if ($active.Count -eq 1) { $active[0].Name } else { "$($active.Count) $Audience" }
    $skipped = @($Rows).Count - $active.Count
    $to = "To: $who" + $(if ($skipped) { " ($skipped disconnected left out)" })
    $message = Show-Composer $to $active
    if (-not $message) { return }
    $failed = Invoke-OnRows $active 'Sending message' { param($row) Send-SessionMessage $row $message.Title $message.Body }
    Show-Result 'Message sent to' $active.Count $failed
    Update-View
}

function Invoke-SignOut([bool]$Force) {
    if ($State.Busy) { return }
    $rows = @(Get-SelectedRows | Where-Object { -not $_.IsMe })     # never your own session
    if ($rows.Count -eq 0) { return }
    $confirmed = if ($Force) {
        Confirm-Action 'force sign out' $rows 'This forces the sign-out even if something on their side is blocking it. Anything they have not saved is lost.' -Danger -SignOut
    } else {
        Confirm-Action 'sign out' $rows 'Windows signs them out normally. Unsaved work may be lost.' -SignOut
    }
    if (-not $confirmed) { Set-Hint 'Nobody was signed out.'; return }
    $doing = if ($Force) { 'Forcing sign-out' } else { 'Signing out' }
    $failed = Invoke-OnRows $rows $doing { param($row) $null = Get-SessionNow $row; Stop-Session $row $Force }
    Show-Result 'Sign-out sent to' $rows.Count $failed
    Start-Refresh
}

function Invoke-SignOutAway {
    if ($State.Busy) { return }
    $rows = @(Get-ShownRows | Where-Object { $_.State -ne 'Active' -and -not $_.IsMe })
    if ($rows.Count -eq 0) { return }
    $text = 'They are disconnected. Signing them out closes whatever they left open, so unsaved work is lost. Anyone who has reconnected in the meantime is left alone.'
    if (-not (Confirm-Action 'sign out' $rows $text -SignOut)) { Set-Hint 'Nobody was signed out.'; return }
    $failed = Invoke-OnRows $rows 'Signing out' {
        param($row)
        if ((Get-SessionNow $row).State -eq 'Active') { throw 'they have reconnected, so they were left alone' }
        Stop-Session $row $false
    }
    Show-Result 'Sign-out sent to' $rows.Count $failed
    Start-Refresh
}

# ------------------------- signing out idle sessions -------------------------

function Update-IdlePicker {
    $p = $State.IdlePicker
    $chip = @($p.Chips.Children | Where-Object { $_.IsChecked }) | Select-Object -First 1
    if (-not $chip) { return }
    $p.Minutes = [int]"$($chip.Tag)"
    $p.Rows = @($p.Candidates | Where-Object { $_.IdleSeconds -ge $p.Minutes * 60 } | Sort-Object IdleSeconds -Descending)
    $n = $p.Rows.Count
    $p.Total.Text = if ($n -eq 1) { '1 session' } else { "$n sessions" }
    $p.Who.Text = if ($n) {
        @($p.Rows | ForEach-Object { "$($_.Name)  ($($_.Host))  -  $(if ($_.State -eq 'Active') { 'idle' } else { "$($_.State)".ToLower() }) $($_.Idle)" }) -join "`n"
    } else { 'Nobody in the list has been idle that long.' }
    $p.Ok.Content = if ($n) { "Sign out $n..." } else { 'Sign out...' }
    $p.Ok.IsEnabled = $n -gt 0
}

# Pick a time limit and see who it catches before anything happens.
function New-IdleWindow($Candidates) {
    $p = New-StyledWindow @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="MAAT" Width="580" SizeToContent="Height" ResizeMode="NoResize" ShowInTaskbar="False"
        WindowStartupLocation="CenterOwner" Background="#F3F4F6" FontFamily="Segoe UI" FontSize="13"
        UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
<!--STYLES-->
  </Window.Resources>
  <StackPanel Margin="24,20,24,20">
    <TextBlock Text="Sign out idle sessions" FontSize="18" FontWeight="SemiBold" Foreground="#111827"/>
    <TextBlock Text="Sign out everyone in the list whose session has not been touched for at least:" Margin="0,8,0,12" Foreground="#374151" TextWrapping="Wrap"/>
    <StackPanel x:Name="Chips" Orientation="Horizontal">
      <RadioButton Content="30 min" Tag="30" Style="{StaticResource Chip}" GroupName="IdleLimit"/>
      <RadioButton Content="1 hour" Tag="60" Style="{StaticResource Chip}" GroupName="IdleLimit"/>
      <RadioButton Content="2 hours" Tag="120" Style="{StaticResource Chip}" GroupName="IdleLimit"/>
      <RadioButton Content="4 hours" Tag="240" Style="{StaticResource Chip}" GroupName="IdleLimit"/>
      <RadioButton Content="8 hours" Tag="480" Style="{StaticResource Chip}" GroupName="IdleLimit"/>
    </StackPanel>
    <TextBlock x:Name="Total" Style="{StaticResource Label}" Margin="0,18,0,6"/>
    <Border Style="{StaticResource Field}" Height="190">
      <ScrollViewer VerticalScrollBarVisibility="Auto">
        <TextBlock x:Name="Who" Margin="12,8" Foreground="#111827" TextWrapping="Wrap" LineHeight="21"/>
      </ScrollViewer>
    </Border>
    <TextBlock Margin="0,10,0,0" Foreground="#6B7280" TextWrapping="Wrap"
               Text="They are signed out normally, so anything unsaved is lost. Each one is checked again first, and anyone who has come back is left alone. Your own session is never included."/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="Cancel" Content="Cancel" Style="{StaticResource Secondary}" IsCancel="True"/>
      <Button x:Name="Ok" Content="Sign out" Style="{StaticResource Primary}" Margin="10,0,0,0" IsEnabled="False"/>
    </StackPanel>
  </StackPanel>
</Window>
'@ 'Chips', 'Total', 'Who', 'Cancel', 'Ok'
    $p.Candidates = @($Candidates); $p.Minutes = 0; $p.Rows = @()
    $State.IdlePicker = $p
    foreach ($chip in $p.Chips.Children) { $chip.Add_Checked({ Update-IdlePicker }) }
    $start = @($p.Chips.Children | Where-Object { "$($_.Tag)" -eq "$DefaultIdleMinutes" }) | Select-Object -First 1
    if (-not $start) { $start = $p.Chips.Children[2] }
    $start.IsChecked = $true
    $p.Ok.Add_Click({ $State.IdlePicker.Window.DialogResult = $true })
    $p
}

function Show-IdlePicker($Candidates) {
    $p = New-IdleWindow $Candidates
    if (Show-Modal $p.Window) { @{ Minutes = $p.Minutes; Rows = @($p.Rows) } }
}

# Asks the hosts again, right now, and returns only the sessions that are still idle for that long.
# A host that does not answer returns nobody: nobody is signed out on a guess.
function Select-StillIdle($Rows, [int]$Minutes) {
    foreach ($group in @($Rows | Group-Object Host)) {
        $members = @($group.Group)
        $idle = @(try { Get-HostIdleTimes $group.Name ([int[]]@($members | ForEach-Object { [int]$_.Session })) } catch { })
        if ($idle.Count -ne $members.Count) { continue }
        for ($i = 0; $i -lt $members.Count; $i++) { if ($idle[$i] -ge $Minutes * 60) { $members[$i] } }
    }
}

function Invoke-SignOutIdle {
    if ($State.Busy) { return }
    $candidates = @(Get-ShownRows | Where-Object { -not $_.IsMe -and $_.IdleSeconds -ge 0 })
    if ($candidates.Count -eq 0) { return }
    $picked = Show-IdlePicker $candidates
    if (-not $picked -or @($picked.Rows).Count -eq 0) { return }
    $limit = if ($picked.Minutes -lt 60) { "$($picked.Minutes) minutes" } elseif ($picked.Minutes -eq 60) { '1 hour' } else { "$($picked.Minutes / 60) hours" }
    $text = "They have been idle for $limit or more. Each one is checked again first, and anyone who has come back is left alone. Unsaved work may be lost."
    if (-not (Confirm-Action 'sign out' $picked.Rows $text -SignOut)) { Set-Hint 'Nobody was signed out.'; return }

    # The list can be half a minute old, and someone may have sat back down since.
    Set-Busy $true
    $null = & $State.Pump 'Checking who is still idle...'
    $still = @(Select-StillIdle $picked.Rows $picked.Minutes)
    Set-Busy $false
    $spared = @($picked.Rows).Count - $still.Count
    if ($still.Count -eq 0) {
        Set-Hint 'Nobody was signed out: everyone picked is active again, or their host could not be checked.'
        Start-Refresh
        return
    }
    $failed = Invoke-OnRows $still 'Signing out' { param($row) $null = Get-SessionNow $row; Stop-Session $row $false }
    Show-Result 'Sign-out sent to' $still.Count $failed
    if ($spared) { foreach ($line in $State.Ui.Hint, $State.Ui.HostHint) { $line.Text = "$($line.Text) $spared left alone: active again, or their host could not be checked." } }
    Start-Refresh
}

function Invoke-Disconnect {
    if ($State.Busy) { return }
    $rows = @(Get-SelectedRows | Where-Object { $_.State -eq 'Active' -and -not $_.IsMe })
    if ($rows.Count -eq 0) { return }
    if (-not (Confirm-Action 'disconnect' $rows 'They are not signed out: their apps keep running and they can reconnect to where they left off.')) { Set-Hint 'Nobody was disconnected.'; return }
    $failed = Invoke-OnRows $rows 'Disconnecting' { param($row) $null = Get-SessionNow $row; Disconnect-Session $row }
    Show-Result 'Disconnected' $rows.Count $failed
    Start-Refresh
}

# The drain mode switch on a session host row. If Azure refuses, the switch goes back.
function Invoke-DrainToggle($Switch) {
    $hostRow = $Switch.DataContext
    $drain = [bool]$Switch.IsChecked
    if ($State.Busy -or -not $hostRow) { $Switch.IsChecked = -not $drain; return }
    Set-Busy $true
    $null = & $State.Pump
    try {
        Set-HostDrain $hostRow $drain
        $hostRow.Drain = $drain
        $State.DrainSet[$hostRow.Key] = @{ Drain = $drain; Until = (Get-Date).AddSeconds(90) }
        Set-Hint $(if ($drain) { "Drain mode is on for $($hostRow.Name): no new sign-ins. People already on it stay." } else { "Drain mode is off for $($hostRow.Name): it takes new sign-ins again." })
    } catch {
        $Switch.IsChecked = -not $drain
        Set-Hint "Could not change drain mode on $($hostRow.Name): $($_.Exception.Message)" -Problem
    }
    Set-Busy $false
    Start-Refresh
}

function New-AppWindow {
    $ui = New-StyledWindow @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="MAAT - Microsoft Azure Avoidance Tool" Width="1296" Height="740" MinWidth="1256" MinHeight="520"
        WindowStartupLocation="CenterScreen" Background="#F3F4F6"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
<!--STYLES-->
  </Window.Resources>
  <Grid>
   <Grid.ColumnDefinitions>
     <ColumnDefinition Width="76"/>
     <ColumnDefinition Width="*"/>
   </Grid.ColumnDefinitions>

   <!-- The rail: one button per component. -->
   <Border Grid.Column="0" Background="#111827">
     <DockPanel LastChildFill="False">
       <TextBlock DockPanel.Dock="Top" Text="MAAT" Margin="0,24,0,22" HorizontalAlignment="Center" FontSize="15" FontWeight="Bold" Foreground="White">
         <TextBlock.ToolTip>
           <TextBlock>Microsoft Azure Avoidance Tool<LineBreak/>Made by Casey Lang</TextBlock>
         </TextBlock.ToolTip>
       </TextBlock>
       <RadioButton x:Name="AvdButton" DockPanel.Dock="Top" Content="AVD" Tag="&#xE7F4;" Style="{StaticResource Rail}" GroupName="Components"
                    IsChecked="True" ToolTip="Azure Virtual Desktop"/>
     </DockPanel>
   </Border>

   <!-- The AVD component. -->
   <Grid x:Name="AvdPanel" Grid.Column="1" Margin="24,20,24,20">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
    </Grid.RowDefinitions>

    <DockPanel Grid.Row="0" LastChildFill="False">
      <StackPanel DockPanel.Dock="Left" Orientation="Horizontal">
        <TextBlock Text="AVD" FontSize="22" FontWeight="SemiBold" Foreground="#111827"/>
        <TextBlock Text="Azure Virtual Desktop" Margin="12,0,0,4" VerticalAlignment="Bottom" Foreground="#9CA3AF"/>
      </StackPanel>
      <TextBlock x:Name="Summary" DockPanel.Dock="Right" VerticalAlignment="Bottom" Margin="0,0,0,3" Foreground="#6B7280"/>
    </DockPanel>

    <Border Grid.Row="1" Margin="0,16,0,0" BorderBrush="#E5E7EB" BorderThickness="0,0,0,1">
      <Grid>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Bottom">
          <RadioButton x:Name="UsersTab" Content="Users" Style="{StaticResource Tab}" GroupName="Tabs" IsChecked="True"/>
          <RadioButton x:Name="HostsTab" Content="Session hosts" Style="{StaticResource Tab}" GroupName="Tabs"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,0,0,8">
          <ToggleButton x:Name="PoolButton" Style="{StaticResource Drop}" ToolTip="Choose which host pools to show">
            <StackPanel Orientation="Horizontal">
              <TextBlock x:Name="PoolText" Text="All host pools"/>
              <Path Data="M0,0 L4,4 L8,0" Stroke="#6B7280" StrokeThickness="1.6" Margin="10,2,0,0" VerticalAlignment="Center"/>
            </StackPanel>
          </ToggleButton>
          <Popup x:Name="PoolPopup" PlacementTarget="{Binding ElementName=PoolButton}" Placement="Bottom" HorizontalOffset="-8" VerticalOffset="-2"
                 StaysOpen="False" AllowsTransparency="True" PopupAnimation="Fade" IsOpen="{Binding IsChecked, ElementName=PoolButton, Mode=TwoWay}">
            <Border x:Name="PoolPanel" Background="White" BorderBrush="#E5E7EB" BorderThickness="1" CornerRadius="8" Margin="8" Padding="6" MinWidth="230">
              <Border.Effect>
                <DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.18"/>
              </Border.Effect>
              <ListBox x:Name="PoolList" SelectionMode="Multiple" BorderThickness="0" Background="Transparent" MaxHeight="320"
                       ItemContainerStyle="{StaticResource TickItem}" ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
            </Border>
          </Popup>
          <Button x:Name="Refresh" Content="Refresh" Style="{StaticResource Secondary}" Margin="8,0,0,0" ToolTip="Read everything again now (F5)"/>
        </StackPanel>
      </Grid>
    </Border>

    <Grid x:Name="UsersPanel" Grid.Row="2">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <Grid Grid.Row="0" Margin="0,14,0,12">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Border Style="{StaticResource Field}">
          <Grid>
            <TextBlock x:Name="SearchHint" Text="Search by name" Margin="13,0,0,0" VerticalAlignment="Center" Foreground="#9CA3AF" IsHitTestVisible="False"/>
            <TextBox x:Name="Search" BorderThickness="0" Background="Transparent" Padding="10,8" VerticalContentAlignment="Center" Foreground="#111827"/>
          </Grid>
        </Border>
        <Button x:Name="MessageAll" Grid.Column="1" Content="Message all" Style="{StaticResource Secondary}" Margin="10,0,0,0" ToolTip="Send a message to every active user in the list"/>
        <Button x:Name="SignOutIdle" Grid.Column="2" Content="Sign out idle..." Style="{StaticResource Secondary}" Margin="8,0,0,0" ToolTip="Sign out everyone in the list who has been idle for a while"/>
        <Button x:Name="SignOutAway" Grid.Column="3" Content="Sign out disconnected" Style="{StaticResource Secondary}" Margin="8,0,0,0" ToolTip="Sign out every disconnected session in the list"/>
      </Grid>

      <Border Grid.Row="1" Background="White" BorderBrush="#E5E7EB" BorderThickness="1" CornerRadius="8" ClipToBounds="True">
        <DataGrid x:Name="List" Style="{StaticResource Sheet}" SelectionMode="Extended">
          <DataGrid.RowStyle>
            <Style TargetType="DataGridRow">
              <Setter Property="Foreground" Value="#9CA3AF"/>
              <Setter Property="Background" Value="White"/>
              <Setter Property="BorderBrush" Value="#F1F5F9"/>
              <Setter Property="BorderThickness" Value="0,0,0,1"/>
              <Style.Triggers>
                <DataTrigger Binding="{Binding State}" Value="Active"><Setter Property="Foreground" Value="#111827"/></DataTrigger>
                <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#F8FAFC"/></Trigger>
                <Trigger Property="IsSelected" Value="True"><Setter Property="Background" Value="#DBEAFE"/></Trigger>
              </Style.Triggers>
            </Style>
          </DataGrid.RowStyle>
          <DataGrid.Columns>
            <DataGridTemplateColumn Width="42" CanUserResize="False" CanUserSort="False">
              <DataGridTemplateColumn.Header>
                <Border x:Name="AllBox" Width="16" Height="16" CornerRadius="4" BorderThickness="1.5" BorderBrush="#9CA3AF" Background="White" Cursor="Hand" ToolTip="Select everyone shown, or no one">
                  <Path Data="M2.5,6.5 L5.5,9.5 L10.5,3.5" Stroke="White" StrokeThickness="2"/>
                </Border>
              </DataGridTemplateColumn.Header>
              <DataGridTemplateColumn.CellTemplate>
                <DataTemplate>
                  <Border Width="16" Height="16" CornerRadius="4" BorderThickness="1.5" HorizontalAlignment="Left" Cursor="Hand">
                    <Border.Style>
                      <Style TargetType="Border">
                        <Setter Property="BorderBrush" Value="#9CA3AF"/>
                        <Setter Property="Background" Value="White"/>
                        <Style.Triggers>
                          <DataTrigger Binding="{Binding IsSelected, RelativeSource={RelativeSource AncestorType=DataGridRow}}" Value="True">
                            <Setter Property="BorderBrush" Value="#2563EB"/>
                            <Setter Property="Background" Value="#2563EB"/>
                          </DataTrigger>
                        </Style.Triggers>
                      </Style>
                    </Border.Style>
                    <Path Data="M2.5,6.5 L5.5,9.5 L10.5,3.5" Stroke="White" StrokeThickness="2"/>
                  </Border>
                </DataTemplate>
              </DataGridTemplateColumn.CellTemplate>
            </DataGridTemplateColumn>
            <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="2*" MinWidth="140" FontWeight="SemiBold" ElementStyle="{StaticResource CellText}"/>
            <DataGridTextColumn Header="Username" Binding="{Binding Username}" Width="1.2*" MinWidth="90" ElementStyle="{StaticResource CellText}"/>
            <DataGridTemplateColumn Header="State" Width="130" SortMemberPath="State">
              <DataGridTemplateColumn.CellTemplate>
                <DataTemplate>
                  <StackPanel Orientation="Horizontal">
                    <Ellipse Width="8" Height="8" Margin="0,1,7,0" VerticalAlignment="Center">
                      <Ellipse.Style>
                        <Style TargetType="Ellipse">
                          <Setter Property="Fill" Value="#CBD5E1"/>
                          <Style.Triggers>
                            <DataTrigger Binding="{Binding State}" Value="Active"><Setter Property="Fill" Value="#16A34A"/></DataTrigger>
                          </Style.Triggers>
                        </Style>
                      </Ellipse.Style>
                    </Ellipse>
                    <TextBlock Text="{Binding State}" VerticalAlignment="Center"/>
                  </StackPanel>
                </DataTemplate>
              </DataGridTemplateColumn.CellTemplate>
            </DataGridTemplateColumn>
            <DataGridTextColumn Header="Idle" Binding="{Binding Idle}" Width="112" SortMemberPath="IdleSeconds"/>
            <DataGridTextColumn Header="Session host" Binding="{Binding Host}" Width="2.2*" MinWidth="140" ElementStyle="{StaticResource CellText}"/>
            <DataGridTextColumn Header="Session" Binding="{Binding Session}" Width="72"/>
            <DataGridTextColumn Header="Signed in" Binding="{Binding SignedIn}" Width="165"/>
            <DataGridTextColumn Header="Host pool" Binding="{Binding HostPool}" Width="1.3*" MinWidth="90" ElementStyle="{StaticResource CellText}"/>
          </DataGrid.Columns>
        </DataGrid>
      </Border>

      <Grid Grid.Row="2" Margin="2,10,2,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <TextBlock x:Name="Selected" Foreground="#6B7280"/>
        <TextBlock x:Name="Hint" Grid.Column="1" Margin="24,0,0,0" TextAlignment="Right" TextTrimming="CharacterEllipsis" Foreground="#6B7280"/>
      </Grid>

      <Grid Grid.Row="3" Margin="0,12,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="Message" Content="Send message" Style="{StaticResource Secondary}" IsEnabled="False" ToolTip="Show a pop-up message on the selected users' screens"/>
          <Button x:Name="Disconnect" Content="Disconnect" Style="{StaticResource Secondary}" Margin="8,0,0,0" IsEnabled="False" ToolTip="Disconnect the selected users without signing them out"/>
          <Button x:Name="SignOut" Content="Sign out" Style="{StaticResource Secondary}" Margin="8,0,0,0" IsEnabled="False" ToolTip="Sign the selected users out normally"/>
          <Button x:Name="ForceSignOut" Content="Force sign out" Style="{StaticResource SecondaryDanger}" Margin="8,0,0,0" IsEnabled="False" ToolTip="End the selected sessions immediately"/>
        </StackPanel>
        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <CheckBox x:Name="Control" Content="Take control" Style="{StaticResource Switch}" ToolTip="Off = view only"/>
          <CheckBox x:Name="Consent" Content="Ask the user for permission first" Margin="22,0,0,0" Style="{StaticResource Switch}" ToolTip="Off = connect without asking"/>
          <Button x:Name="Shadow" Content="Shadow session" Style="{StaticResource Primary}" Margin="24,0,0,0" IsEnabled="False" ToolTip="Shadow the selected user (Enter)"/>
        </StackPanel>
      </Grid>
    </Grid>

    <Grid x:Name="HostsPanel" Grid.Row="2" Visibility="Collapsed">
      <Grid.RowDefinitions>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <Border Grid.Row="0" Margin="0,14,0,0" Background="White" BorderBrush="#E5E7EB" BorderThickness="1" CornerRadius="8" ClipToBounds="True">
        <DataGrid x:Name="HostList" Style="{StaticResource Sheet}" SelectionMode="Single" RowHeight="46">
          <DataGrid.RowStyle>
            <Style TargetType="DataGridRow">
              <Setter Property="Foreground" Value="#111827"/>
              <Setter Property="Background" Value="White"/>
              <Setter Property="BorderBrush" Value="#F1F5F9"/>
              <Setter Property="BorderThickness" Value="0,0,0,1"/>
              <Style.Triggers>
                <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#F8FAFC"/></Trigger>
              </Style.Triggers>
            </Style>
          </DataGrid.RowStyle>
          <DataGrid.Columns>
            <DataGridTextColumn Header="Session host" Binding="{Binding Name}" Width="2.2*" MinWidth="150" FontWeight="SemiBold" ElementStyle="{StaticResource CellText}"/>
            <DataGridTextColumn Header="Host pool" Binding="{Binding HostPool}" Width="1.2*" MinWidth="90" ElementStyle="{StaticResource CellText}"/>
            <DataGridTemplateColumn Header="Status" Width="165" SortMemberPath="Status">
              <DataGridTemplateColumn.CellTemplate>
                <DataTemplate>
                  <StackPanel Orientation="Horizontal">
                    <Ellipse Width="8" Height="8" Margin="0,1,7,0" VerticalAlignment="Center">
                      <Ellipse.Style>
                        <Style TargetType="Ellipse">
                          <Setter Property="Fill" Value="#DC2626"/>
                          <Style.Triggers>
                            <DataTrigger Binding="{Binding Status}" Value="Available"><Setter Property="Fill" Value="#16A34A"/></DataTrigger>
                            <DataTrigger Binding="{Binding Status}" Value="NeedsAssistance"><Setter Property="Fill" Value="#F59E0B"/></DataTrigger>
                            <DataTrigger Binding="{Binding Status}" Value="Upgrading"><Setter Property="Fill" Value="#F59E0B"/></DataTrigger>
                            <DataTrigger Binding="{Binding Status}" Value="Shutdown"><Setter Property="Fill" Value="#CBD5E1"/></DataTrigger>
                          </Style.Triggers>
                        </Style>
                      </Ellipse.Style>
                    </Ellipse>
                    <TextBlock Text="{Binding StatusText}" VerticalAlignment="Center"/>
                  </StackPanel>
                </DataTemplate>
              </DataGridTemplateColumn.CellTemplate>
            </DataGridTemplateColumn>
            <DataGridTemplateColumn Header="Users" Width="190" SortMemberPath="Sessions">
              <DataGridTemplateColumn.CellTemplate>
                <DataTemplate>
                  <StackPanel VerticalAlignment="Center">
                    <TextBlock Text="{Binding Users}"/>
                    <ProgressBar Value="{Binding Fill, Mode=OneWay}" Maximum="1" Width="120" Margin="0,5,0,0" HorizontalAlignment="Left"
                                 ToolTip="Sessions on this host against the host pool's session limit">
                      <ProgressBar.Style>
                        <Style TargetType="ProgressBar" BasedOn="{StaticResource Meter}">
                          <Style.Triggers>
                            <DataTrigger Binding="{Binding Load}" Value="None"><Setter Property="Visibility" Value="Collapsed"/></DataTrigger>
                            <DataTrigger Binding="{Binding Load}" Value="High"><Setter Property="Foreground" Value="#F59E0B"/></DataTrigger>
                            <DataTrigger Binding="{Binding Load}" Value="Full"><Setter Property="Foreground" Value="#DC2626"/></DataTrigger>
                          </Style.Triggers>
                        </Style>
                      </ProgressBar.Style>
                    </ProgressBar>
                  </StackPanel>
                </DataTemplate>
              </DataGridTemplateColumn.CellTemplate>
            </DataGridTemplateColumn>
            <DataGridTemplateColumn Header="Drain mode" Width="120" SortMemberPath="Drain">
              <DataGridTemplateColumn.CellTemplate>
                <DataTemplate>
                  <CheckBox Style="{StaticResource Switch}" IsChecked="{Binding Drain, Mode=OneWay}" ToolTip="On = this host takes no new sign-ins. People already on it stay."/>
                </DataTemplate>
              </DataGridTemplateColumn.CellTemplate>
            </DataGridTemplateColumn>
            <DataGridTextColumn Header="Health" Binding="{Binding Health}" Width="2*" MinWidth="120" ElementStyle="{StaticResource CellText}"/>
            <DataGridTextColumn Header="Last heartbeat" Binding="{Binding Heartbeat}" Width="165"/>
          </DataGrid.Columns>
        </DataGrid>
      </Border>
      <Grid Grid.Row="1" Margin="2,10,2,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <TextBlock x:Name="HostSummary" Foreground="#6B7280"/>
        <TextBlock x:Name="HostHint" Grid.Column="1" Margin="24,0,0,0" TextAlignment="Right" TextTrimming="CharacterEllipsis" Foreground="#6B7280"/>
      </Grid>
    </Grid>
   </Grid>
  </Grid>
</Window>
'@ 'AvdButton', 'AvdPanel', 'Summary', 'UsersTab', 'HostsTab', 'PoolButton', 'PoolText', 'PoolPopup', 'PoolPanel', 'PoolList', 'Refresh', 'UsersPanel', 'HostsPanel',
    'SearchHint', 'Search', 'MessageAll', 'SignOutIdle', 'SignOutAway', 'List', 'AllBox', 'Selected', 'Hint',
    'Message', 'Disconnect', 'SignOut', 'ForceSignOut', 'Control', 'Consent', 'Shadow', 'HostList', 'HostSummary', 'HostHint'
    $window = $ui.Window
    $State.Window = $window
    $State.Ui = $ui
    $ui.Control.IsChecked = $DefaultControl
    $ui.Consent.IsChecked = $DefaultConsent

    # Lets the window repaint and stay responsive between Azure calls.
    $State.Pump = {
        param($Text)
        if ($Text) { $State.Ui.Summary.Text = $Text }
        $State.Window.Dispatcher.Invoke([Action] {}, [System.Windows.Threading.DispatcherPriority]::Background)
    }

    try {   # borrow the Remote Desktop icon for the title bar and taskbar
        $icon = [System.Drawing.Icon]::ExtractAssociatedIcon("$env:SystemRoot\System32\mstsc.exe")
        $window.Icon = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
            $icon.Handle, [System.Windows.Int32Rect]::Empty, [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
    } catch { }

    # Each component has a button in the rail and a panel beside it, named <Component>Button and <Component>Panel.
    $showComponent = {
        foreach ($name in $State.Components) {
            $State.Ui["${name}Panel"].Visibility = if ($State.Ui["${name}Button"].IsChecked) { 'Visible' } else { 'Collapsed' }
        }
    }
    foreach ($name in $State.Components) { $ui["${name}Button"].Add_Checked($showComponent) }

    $showTab = {
        $users = [bool]$State.Ui.UsersTab.IsChecked
        $State.Ui.UsersPanel.Visibility = if ($users) { 'Visible' } else { 'Collapsed' }
        $State.Ui.HostsPanel.Visibility = if ($users) { 'Collapsed' } else { 'Visible' }
    }
    $ui.UsersTab.Add_Checked($showTab)
    $ui.HostsTab.Add_Checked($showTab)
    $ui.PoolList.Add_SelectionChanged({ if (-not $State.Quiet) { Update-View } })
    $ui.Search.Add_TextChanged({ Update-View -FromSearch })
    $ui.List.Add_SelectionChanged({ if (-not $State.Quiet) { Set-Hint ''; Update-Selection } })
    $ui.Refresh.Add_Click({ Invoke-Refresh })
    $ui.Shadow.Add_Click({ Invoke-Shadow })
    $ui.Message.Add_Click({ Invoke-Message (Get-SelectedRows) 'selected users' })
    $ui.MessageAll.Add_Click({ Invoke-Message (Get-ShownRows) 'users' })
    $ui.Disconnect.Add_Click({ Invoke-Disconnect })
    $ui.SignOut.Add_Click({ Invoke-SignOut $false })
    $ui.ForceSignOut.Add_Click({ Invoke-SignOut $true })
    $ui.SignOutAway.Add_Click({ Invoke-SignOutAway })
    $ui.SignOutIdle.Add_Click({ Invoke-SignOutIdle })
    $ui.HostList.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
        if ($_.OriginalSource -is [System.Windows.Controls.CheckBox]) { Invoke-DrainToggle $_.OriginalSource }
    })

    # The tick-box column: a click there adds or removes that one row, and the
    # box in its header selects everyone shown or no one.
    $ui.List.Add_PreviewMouseLeftButtonDown({
        $hit = Get-Ancestor $_.OriginalSource ([System.Windows.Controls.DataGridCell], [System.Windows.Controls.Primitives.DataGridColumnHeader])
        if (-not $hit -or -not $hit.Column -or $hit.Column.DisplayIndex -ne 0) { return }
        $_.Handled = $true
        $list = $State.Ui.List
        if ($hit -is [System.Windows.Controls.DataGridCell]) {
            $row = Get-Ancestor $hit ([System.Windows.Controls.DataGridRow])
            $row.IsSelected = -not $row.IsSelected
        } elseif ($list.SelectedItems.Count -eq $list.Items.Count) {
            $list.UnselectAll()
        } else {
            $list.SelectAll()
        }
    })
    $ui.List.Add_MouseDoubleClick({
        # Only a double-click on a row's text counts, not the tick box or a column header.
        $cell = Get-Ancestor $_.OriginalSource ([System.Windows.Controls.DataGridCell])
        if ($cell -and $cell.Column.DisplayIndex -ne 0) { Invoke-Shadow }
    })
    $window.Add_PreviewKeyDown({
        if ($_.Key -eq 'F5') { $_.Handled = $true; Invoke-Refresh }
        elseif ($_.Key -eq 'Return' -and $State.Ui.UsersTab.IsChecked) { $_.Handled = $true; Invoke-Shadow }
        elseif ($_.Key -eq 'Escape') { $State.Ui.Search.Text = ''; [void]$State.Ui.Search.Focus() }
    })
    $window.Add_Loaded({ if ($State.Window.ShowActivated) { [void]$State.Window.Activate(); [void]$State.Ui.Search.Focus() } })
    $window.Add_Closed({ if ($State.Timer) { $State.Timer.Stop() } })

    $State.Timer = New-Object System.Windows.Threading.DispatcherTimer
    $State.Timer.Interval = [TimeSpan]::FromMilliseconds(500)
    $State.Timer.Add_Tick({ Invoke-Tick })
    $window
}

try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Drawing
    Install-MissingModules
    Connect-Azure
    Write-Host 'Reading host pools, sessions and session hosts from Azure...'
    $first = Get-Data
    $window = New-AppWindow
    Set-Data $first
    Update-View
    try { Start-Reader } catch { $State.BackgroundBroken = $true }
    $State.RefreshStarted = Get-Date
    $State.Timer.Start()
    Set-ConsoleVisible $false
    [void]$window.ShowDialog()
} catch {
    try { Set-ConsoleVisible $true } catch { }
    Write-Host ''
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
