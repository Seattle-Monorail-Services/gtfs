#Requires -Version 7
<#
.SYNOPSIS
    Builds 96_gtfs.zip from the files in this folder.

.DESCRIPTION
    standard-schedule.csv  The normal week. The feed's start and expiry dates are taken from here.
    exceptions.csv         Dates that differ from the normal week. Each row replaces the whole day.
    static\                Feed files that rarely change, copied as they are.

    Hours are open-close in 24-hour time. Trains leave Seattle Center every 10 minutes from
    opening up to and including closing time, and Westlake 5 minutes after each of those, so a
    21:00 close has a last Westlake train at 21:05. Times after midnight belong to the day that is
    ending and keep counting past 24:00, so 12:20am is 24:20. Separate two periods in one day
    with a semicolon. Use "closed" for no service.

    exceptions.csv is public. Do not put private event names in it.

.EXAMPLE
    ./source/build-feed.ps1 -Version 2026-Dec-A
#>
param(
    [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9.-]+$')] [string] $Version,
    [string] $OutputPath = (Join-Path $PSScriptRoot '..' '96_gtfs.zip')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$HeadwayMinutes = 10
$TravelMinutes = 3
$WestlakeOffsetMinutes = 5
$weekdays = 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'sunday'
$invariant = [cultureinfo]::InvariantCulture

function ConvertTo-Date([string] $Text) {
    [datetime]::ParseExact($Text, 'yyyy-MM-dd', $invariant)
}

function Format-Time([int] $Minutes) {
    '{0:00}:{1:00}:00' -f [math]::Floor($Minutes / 60), ($Minutes % 60)
}

# Seattle Center departure times, in minutes after the start of the service day.
function Get-Departures([string] $Hours) {
    $previousClose = -1
    foreach ($period in $Hours.Split(';')) {
        if ($period -notmatch '^(\d\d):([0-5]\d)-(\d\d):([0-5]\d)$') { throw "Cannot read hours '$Hours'." }
        $open = [int]$Matches[1] * 60 + [int]$Matches[2]
        $close = [int]$Matches[3] * 60 + [int]$Matches[4]
        if ($close -le $open) { throw "Hours '$Hours' close before they open. Write midnight as 24:00." }
        if ($open -le $previousClose) { throw "Hours '$Hours' have overlapping periods." }
        for ($t = $open; $t -le $close; $t += $HeadwayMinutes) { $t }
        $previousClose = $close
    }
    # Catches 11:00 typed for 23:00. Real days end between noon and 6am.
    if ($previousClose -lt 12 * 60 -or $previousClose -gt 30 * 60) { throw "Hours '$Hours' end at an unlikely time." }
}

$standard = @(Import-Csv (Join-Path $PSScriptRoot 'standard-schedule.csv'))
$exceptions = @(Import-Csv (Join-Path $PSScriptRoot 'exceptions.csv'))

$feedStart = $standard.start_date | ForEach-Object { ConvertTo-Date $_ } | Sort-Object | Select-Object -First 1
$feedEnd = $standard.end_date | ForEach-Object { ConvertTo-Date $_ } | Sort-Object | Select-Object -Last 1

$calendar = @('service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date')
$calendarDates = @('date,service_id,exception_type')
$services = [ordered]@{}

foreach ($row in $standard) {
    if ($services.Contains($row.service_id)) { throw "Standard schedule '$($row.service_id)' is listed twice." }
    if ($weekdays | Where-Object { $row.$_ -notin '0', '1' }) { throw "Standard schedule '$($row.service_id)' needs 0 or 1 for every weekday." }
    $services[$row.service_id] = $row.hours
    $flags = ($weekdays | ForEach-Object { $row.$_ }) -join ','
    $calendar += '{0},{1},{2:yyyyMMdd},{3:yyyyMMdd}' -f $row.service_id, $flags, (ConvertTo-Date $row.start_date), (ConvertTo-Date $row.end_date)
}

# Every date must have exactly one standard schedule: a gap shows no trains, an overlap shows them twice.
$standardByDate = @{}
for ($date = $feedStart; $date -le $feedEnd; $date = $date.AddDays(1)) {
    $weekday = $date.DayOfWeek.ToString().ToLowerInvariant()
    $matching = @($standard | Where-Object {
            $_.$weekday -eq '1' -and $date -ge (ConvertTo-Date $_.start_date) -and $date -le (ConvertTo-Date $_.end_date)
        })
    $key = $date.ToString('yyyy-MM-dd', $invariant)
    if ($matching.Count -ne 1) { throw "$key has $($matching.Count) standard schedules; expected exactly 1." }
    $standardByDate[$key] = $matching[0].service_id
}

$seen = @{}
foreach ($row in $exceptions) {
    $date = ConvertTo-Date $row.date
    if ($date.ToString('ddd', $invariant) -ne $row.day) { throw "$($row.date) is a $($date.ToString('dddd', $invariant)), not $($row.day)." }
    if ($seen[$row.date]) { throw "$($row.date) is listed twice." }
    $seen[$row.date] = $true

    if (-not $standardByDate.ContainsKey($row.date)) { throw "$($row.date) is outside the standard schedule's dates." }

    $calendarDates += '{0:yyyyMMdd},{1},2' -f $date, $standardByDate[$row.date]
    if ($row.hours -ne 'closed') {
        $serviceId = 'special_' + ($row.hours -replace ':' -replace '[-;]', '_')
        $services[$serviceId] = $row.hours
        $calendarDates += '{0:yyyyMMdd},{1},1' -f $date, $serviceId
    }
}

$trips = [System.Collections.Generic.List[string]]::new()
$stopTimes = [System.Collections.Generic.List[string]]::new()
$trips.Add('service_id,route_id,trip_id,trip_headsign,shape_id,direction_id,wheelchair_accessible,bikes_allowed')
$stopTimes.Add('trip_id,stop_id,arrival_time,departure_time,stop_sequence,timepoint')

function Add-Trip([string] $ServiceId, [int] $Departs, [string] $Bound, [string] $Headsign, [int] $Direction, [string] $From, [string] $To) {
    $tripId = '{0}_{1}_{2}' -f $Bound, $ServiceId, (Format-Time $Departs).Substring(0, 5).Replace(':', '')
    $leave = Format-Time $Departs
    $arrive = Format-Time ($Departs + $TravelMinutes)
    $trips.Add("$ServiceId,SCM,$tripId,$Headsign,FifthAve${Bound}_shape,$Direction,1,1")
    $stopTimes.Add("$tripId,$From,$leave,$leave,1,0")
    $stopTimes.Add("$tripId,$To,$arrive,$arrive,2,0")
}

foreach ($serviceId in $services.Keys) {
    foreach ($departs in Get-Departures $services[$serviceId]) {
        Add-Trip $serviceId $departs 'SB' 'Westlake' 0 'SC' 'WL'
        Add-Trip $serviceId ($departs + $WestlakeOffsetMinutes) 'NB' 'Seattle Center' 1 'WL' 'SC'
    }
}

$feedInfo = @(
    'feed_version,feed_start_date,feed_end_date,feed_publisher_name,feed_lang,feed_contact_email,feed_publisher_url'
    '{0},{1:yyyyMMdd},{2:yyyyMMdd},Seattle Monorail Services,en,info@seattlemonorail.com,https://www.seattlemonorail.com' -f $Version, $feedStart, $feedEnd
)

$files = [ordered]@{}
foreach ($name in 'agency.txt', 'fare_attributes.txt', 'routes.txt', 'shapes.txt', 'stops.txt') {
    $files[$name] = [System.IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'static' $name))
}
$generated = [ordered]@{
    'calendar.txt' = $calendar; 'calendar_dates.txt' = $calendarDates; 'feed_info.txt' = $feedInfo
    'stop_times.txt' = $stopTimes; 'trips.txt' = $trips
}
foreach ($name in $generated.Keys) {
    $files[$name] = [System.Text.UTF8Encoding]::new($false).GetBytes(($generated[$name] -join "`r`n") + "`r`n")
}

# Built in memory first, so a failure never leaves a half-written feed behind.
$buffer = [System.IO.MemoryStream]::new()
$zip = [System.IO.Compression.ZipArchive]::new($buffer, [System.IO.Compression.ZipArchiveMode]::Create, $true)
foreach ($name in $files.Keys) {
    $entry = $zip.CreateEntry($name)
    $entry.LastWriteTime = [System.DateTimeOffset]::new($feedStart, [timespan]::Zero) # fixed, so rebuilding unchanged data gives an identical zip
    $stream = $entry.Open()
    $stream.Write($files[$name], 0, $files[$name].Length)
    $stream.Dispose()
}
$zip.Dispose()
$OutputPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutputPath)
[System.IO.File]::WriteAllBytes($OutputPath, $buffer.ToArray())

'Built {0}: version {1}, valid {2:yyyy-MM-dd} to {3:yyyy-MM-dd}, {4} exception dates, {5} trips.' -f `
    $OutputPath, $Version, $feedStart, $feedEnd, $exceptions.Count, ($trips.Count - 1)
