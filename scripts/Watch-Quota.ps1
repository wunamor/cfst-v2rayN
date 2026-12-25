param(
  [switch]$Once,              # 只扫描一次就退出（调试用）
  [switch]$Status,            # 只打印当前状态，不进入循环
  [string]$SwitchBucket = '', # 人工切到指定桶（us / hk-a / hk-b / aliyun），带探针自证
  [string]$Clear = ''         # 人工清掉台账记录（成员名，或 'all' 清空全部）
)

# ============================================================================
# 额度守护：opencode 免费额度用完后，自动把出口切到下一个"额度桶"
# ============================================================================
# 背景：opencode 免费模型按源 IP 计量。一个桶（源 IP）用完后，换一个出口 IP
# 可以继续免费用（不伪造客户端标识、不买 OpenCode Go）。
# 四个桶（data\quota_active）：
#   us     -> v2rayN 的 10808。**只是端口别名**：出口由 v2rayN 当时跑的配置决定，
#             必须确认内核 remarks=CFST-AUTO-mux 才是我们的美国源站（见身份闸门）
#   hk-a   -> 香港机器 IPv4 #1（本地 xray 10818）
#   hk-b   -> 香港机器 IPv4 #2（本地 xray 10828）
#   aliyun -> 阿里云机器单一出口（本地 xray 10838）
# 杭州节点已备案，跳过。
#
# 触发判据（两条，互不混淆）：
#   * 额度：opencode 日志出现 "Free usage limit reached"（兼容 AI.Error.QuotaExceeded）。
#     只读日志尾部增量，启动时把偏移置到文件末尾，历史错误不会误触发。
#   * 链路：shim 写的 data\tunnel_fail 在 180s 内累计 3 次 → 先自愈（-Ensure）；
#     重载仍不可达就换桶（[SWITCH-ROUTE]，2026-12-24 补，见 docs\bugs.md #22 ——
#     原先只记 route 台账不换桶，us 坏了 6 小时没人接手）。
#
# 归因纪律（docs\bugs.md #22）：额度是按**出口 IP** 计的，桶名只是别名。
#   * 出口身份说不清的桶（如 us 但内核不是 mux）→ 只记 route 30min，不记 8h quota
#   * 直连腿（CGNAT/热点，IP 会变）→ 一律 route 短冷却，绝不 8h 锁死兜底路
#   * 同一出口 IP 被多个桶共用 → 一并记账，省一次白跑的切换
#
# 动作链（只在 proxy_mode=proxy 时执行）：
#   1. 按出口池优先级（us -> hk-a -> hk-b -> aliyun -> us）找下一个**有身份**的桶，写 data\quota_active
#   2. 若目标桶是本地 xray 桶：确保/重启本地额度桶隧道（scripts\Start-TunnelHK.ps1 -Ensure）
#   3. 发 1 条 `opencode run` 最小请求自证（走 shim，自然走新桶）
#   4. 探针失败 -> 回滚到一个同样有身份的桶（不是无脑回旧桶），记 [ABORT]，冷却；
#   5. 无论成败，把 data\shim_recycle 序号 +1（10 分钟最多 3 次）：shim 会断开
#      所有已建立连接，客户端重连后才会用上新的出口——老连接不会自己迁移。
#      成功 -> 记 [SWITCH]，清空偏移到文件末尾（探针自身产生的日志不重复触发）
#
# 人工开关：-Status 看全景（含每桶身份判定）；-SwitchBucket <桶> 人工切桶并自证；
# -Clear <成员|all> 清台账。三者都不抢守护的单实例，台账按 mtime 自动同步。
#
# 单实例：互斥量 Local\CFST-QuotaWatch，重复启动直接退出。
# 日志：data\quota_watch.log（>2MB 轮转 .1）。
# 由根目录 Start-QuotaWatch.vbs 静默启动（已挂用户启动目录）。
# CFST_QUOTA_WATCH=0 可关闭。
# ============================================================================

$ErrorActionPreference = 'Continue'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

# .env：已有环境变量优先（与其余脚本一致）
$envFile = Join-Path $ProjectRoot '.env'
if (Test-Path $envFile) {
  Get-Content $envFile -Encoding UTF8 | ForEach-Object {
    $line = $_.Trim()
    if ($line -and -not $line.StartsWith('#') -and $line.Contains('=')) {
      $i = $line.IndexOf('=')
      $k = $line.Substring(0, $i).Trim()
      $v = $line.Substring($i + 1).Trim()
      if (-not [Environment]::GetEnvironmentVariable($k)) { [Environment]::SetEnvironmentVariable($k, $v) }
    }
  }
}

$logFile = Join-Path $ProjectRoot 'data\quota_watch.log'
$quotaFile = Join-Path $ProjectRoot 'data\quota_active'
# 出口池快照（Gen-Sub 每轮产出，带 generation）与持久台账（本脚本拥有写入权）
$poolFile = Join-Path $ProjectRoot 'data\egress_pool.json'
$ledgerFile = Join-Path $ProjectRoot 'data\egress_ledger'
# shim 写的隧道失效信号：'路断了'与'额度没了'必须分开记，见 docs\bugs.md #17
$tunnelFailFile = Join-Path $ProjectRoot 'data\tunnel_fail'
$modeFile = Join-Path $ProjectRoot 'data\proxy_mode'
$healthFile = Join-Path $ProjectRoot 'data\tunnel_health'
$recycleFile = Join-Path $ProjectRoot 'data\shim_recycle'
$recycleHistFile = Join-Path $ProjectRoot 'data\shim_recycle.hist'
$RecycleEnabled = ($env:CFST_SHIM_RECYCLE -ne '0')
$RecycleMaxPer10Min = 3
$shimLogFile = Join-Path $ProjectRoot 'data\shim_proxy.log'
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Log([string]$Message) {
  $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message
  Write-Host $line
  try {
    if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 2MB) {
      Move-Item -Path $logFile -Destination ($logFile + '.1') -Force
    }
    [System.IO.File]::AppendAllText($logFile, ($line + "`r`n"), $utf8NoBom)
  } catch { }
}

function Get-IntEnv([string]$Name, [int]$Default) {
  $v = 0
  $raw = [Environment]::GetEnvironmentVariable($Name)
  if ([int]::TryParse($raw, [ref]$v) -and $v -gt 0) { return $v }
  return $Default
}

function Get-HotspotPreferBucket {
  # 热点模式（proxy_mode=quota）优先对齐的额度桶。
  # 约定：环境变量或 .env 未设置 -> 默认 aliyun；显式设为空 -> 禁用（返回 ''）。
  $name = 'CFST_HOTSPOT_PREFER_BUCKET'
  $raw = [Environment]::GetEnvironmentVariable($name)
  if ($null -ne $raw) { return ('' + $raw).Trim().ToLower() }
  try {
    if (Test-Path $envFile) {
      foreach ($line in [System.IO.File]::ReadAllLines($envFile, [Text.Encoding]::UTF8)) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $i = $t.IndexOf('=')
        if ($i -lt 0) { continue }
        if ($t.Substring(0, $i).Trim() -eq $name) { return $t.Substring($i + 1).Trim().ToLower() }
      }
    }
  } catch { }
  return 'aliyun'
}

# ---- 参数 ----
$Interval = Get-IntEnv 'CFST_QUOTA_WATCH_INTERVAL' 30
$ProbeTimeout = Get-IntEnv 'CFST_QUOTA_PROBE_TIMEOUT' 120
$Model = $env:CFST_QUOTA_MODEL
if ([string]::IsNullOrWhiteSpace($Model)) { $Model = 'opencode/deepseek-v4.1-flash-free' }
$HkEnabled = ($env:CFST_TUNNEL_HK -ne '0')
$AliEnabled = ($env:CFST_TUNNEL_ALIYUN -eq '1')
$CooldownSec = 600   # 探针失败后的冷却，避免来回折腾

# ---- opencode 日志路径 ----
$OpenCodeLog = $env:CFST_OPENCODE_LOG
if ([string]::IsNullOrWhiteSpace($OpenCodeLog)) {
  $OpenCodeLog = Join-Path $env:USERPROFILE '.local\share\opencode\log\opencode.log'
}

# ============================================================================
# 出口成员清单（2026-12-17 改为"池优先"）
# 优先读 data\egress_pool.json —— 它是 Gen-Sub 每轮刷新产出的、带 generation 的池快照。
# 为什么：加一个出口以前要改三处（shim 的 BUCKET_PORTS、这里的 $BucketOrder、心跳的端口表），
# 现在 Gen-Sub 是唯一生产者，池里的 priority 就是轮换顺序。
# 池"太旧"就退回 .env 推导：默认阈值 21600s（2 个刷新周期）。订阅流水线停了的时候，
# 绝不能拿一份早已作废的成员清单当真——docs\bugs.md #17 的根因正是"消费者信了过期配置"。
# ============================================================================
$script:PoolGen = 0
$script:PoolAgeSec = -1
$BucketOrder = @()
$BucketPorts = @{}
$BucketOwner = @{}
# 池里带的实测出口 IP（Gen-Sub 刷新时逐个隧道口问一次 cloudflare trace 白拿的）。
# 额度是按**出口 IP** 计的，桶名只是别名：归因时要拿它把"桶"翻译成"谁的 IP"。
$BucketEgress = @{}

$poolStaleSec = 21600
$pp = 0
if ([int]::TryParse($env:CFST_POOL_STALE_SEC, [ref]$pp) -and $pp -ge 600) { $poolStaleSec = $pp }

# 读池快照。**每轮都要重读**：额度守护一跑就是几天，而 data\egress_pool.json 是 Gen-Sub
# 每 6 小时重写的。原先只在启动时读一次，守护里的 priority / 端口 / egress_ip 一整天都不再
# 更新（2026-12-24 发现）—— 换血后的新出口、新加的桶都要等重启才生效，身份闸门拿到的也是
# 昨天的出口。函数内的赋值必须带 $script: 前缀，否则只作用于局部作用域。
function Load-EgressPool {
  $script:PoolGen = 0
  $script:PoolAgeSec = -1
  $script:BucketOrder = @()
  $script:BucketPorts = @{}
  $script:BucketOwner = @{}
  $script:BucketEgress = @{}

  if (Test-Path $poolFile) {
    try {
      $pj = [System.IO.File]::ReadAllText($poolFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
      $gen = [long]0
      if ([long]::TryParse(('' + $pj.generation), [ref]$gen) -and $gen -gt 0) { $script:PoolGen = $gen }
      # PS 5.1 的 ConvertTo-Json 对单元素数组会塌成对象，这里统一成数组再判
      $members = @($pj.members)
      if ($script:PoolGen -gt 0 -and $members.Count -gt 0) {
        $script:PoolAgeSec = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $script:PoolGen
        if ($script:PoolAgeSec -le $poolStaleSec) {
          foreach ($m in ($members | Sort-Object { [int]$_.priority })) {
            $id = ('' + $m.id).ToLower()
            $pt = 0
            if (-not [int]::TryParse(('' + $m.port), [ref]$pt) -or $pt -le 0) { continue }
            if ($script:BucketOrder -notcontains $id) {
              $script:BucketOrder += $id
              $script:BucketPorts[$id] = $pt
              $script:BucketOwner[$id] = ('' + $m.owner)
              $eg = ('' + $m.egress_ip).Trim()
              if ($eg) { $script:BucketEgress[$id] = $eg }
            }
          }
        } else {
          Write-Host ("[WARN] egress_pool.json 已 {0}s 未更新（阈值 {1}s），本轮退回 .env 推导" -f $script:PoolAgeSec, $poolStaleSec)
        }
      }
    } catch {
      Write-Host ("[WARN] 解析 egress_pool.json 失败（{0}），退回 .env 推导" -f $_.Exception.Message)
    }
  }

  # 兜底：池不可用时与旧版行为完全一致（绝不因为池缺失就罢工）
  if (-not $script:BucketOrder.Count) {
    $script:BucketOrder = @('us')
    $script:BucketPorts = @{ 'us' = Get-IntEnv 'CFST_TUNNEL_PORT' 10808 }
    $script:BucketOwner = @{ 'us' = 'v2rayN' }
    if ($HkEnabled) {
      $script:BucketOrder += @('hk-a', 'hk-b')
      $script:BucketPorts['hk-a'] = Get-IntEnv 'CFST_TUNNEL_PORT_HK_A' 10818
      $script:BucketPorts['hk-b'] = Get-IntEnv 'CFST_TUNNEL_PORT_HK_B' 10828
      $script:BucketOwner['hk-a'] = 'xray_hk'
      $script:BucketOwner['hk-b'] = 'xray_hk'
    }
    if ($AliEnabled) {
      $script:BucketOrder += 'aliyun'
      $script:BucketPorts['aliyun'] = Get-IntEnv 'CFST_TUNNEL_PORT_ALIYUN' 10838
      $script:BucketOwner['aliyun'] = 'xray_hk'
    }
  }
}
Load-EgressPool

# 人工排除名单（临时 override）。注意：**优先靠台账自动学习**，这个只在"明知某个出口没额度、
# 又不想让它白跑一次探针"时手动用；正常情况下应当留空（2026-12-17 决定：不再写死 us）。
$SkipBuckets = @()
if (-not [string]::IsNullOrWhiteSpace($env:CFST_QUOTA_SKIP_BUCKETS)) {
  $SkipBuckets = @($env:CFST_QUOTA_SKIP_BUCKETS -split ',' |
    ForEach-Object { $_.Trim().ToLower() } |
    Where-Object { $_ } |
    Where-Object { $BucketOrder -contains $_ })
}

# 热点偏好桶（2026-12-25）：默认 aliyun，显式空值禁用；不在当前出口池里等同禁用。
$HotspotPrefer = Get-HotspotPreferBucket
if ($HotspotPrefer -and ($BucketOrder -notcontains $HotspotPrefer)) {
  Write-Host ("[WARN] CFST_HOTSPOT_PREFER_BUCKET={0} 不在当前出口池（{1}），热点偏好已禁用" -f $HotspotPrefer, ($BucketOrder -join ' / '))
  $HotspotPrefer = ''
}

function Get-ActiveBucket {
  try {
    if (Test-Path $quotaFile) {
      $v = ([System.IO.File]::ReadAllText($quotaFile)).Trim().ToLower()
      if ($BucketOrder -contains $v) { return $v }
    }
  } catch { }
  return 'us'
}

function Set-ActiveBucket([string]$Bucket) {
  [System.IO.File]::WriteAllText($quotaFile, $Bucket, $utf8NoBom)
}

# ============================================================================
# 出口台账 data\egress_ledger（2026-12-17 新增）
# ============================================================================
# 为什么必须有它：
#   1) 额度重置时刻**没有任何官方字段可读**——翻遍当前 30MB opencode 日志（跨 2026-09-02 至今），
#      95 条额度错误里除错误文本外一个时间字段都没有（retryAfterMs / "reset at" / resetAt
#      全部 0 命中，那 18 条 "20:29" 是无关的日志时间戳）。所以只能"标住 + 退避复探 + 学样本"。
#   2) 此前的失败知识只存在内存 $failedBuckets 里，守护一重启就忘。2026-12-16 实测：us 已确认
#      耗尽，重启后又被当候选试了一遍，白烧一轮探针 + 一次连接回收（docs\bugs.md #17）。
#   3) "隧道不可达"和"额度耗尽"必须分开记：今天能拿到额度文案恰恰证明那条连接**到达了网关**
#      （实测 -4 直连 opencode.ai = 200/2.05s），是"该出口没额度"，不是"路断了"。把两类混在
#      一起，就会把好桶误判成耗尽。
#
# 格式（无 BOM、LF、每行一条；同一成员最多一条 E 记录，改动时整文件重写，读侧忽略未知类型）：
#   E|member|kind|until_epoch|step|marked_at|reason      kind = quota（额度耗尽）| route（不可达）
#   R|member|epoch                                       复探恢复样本，用于学出重置时刻（最多留 5 条）
# ============================================================================

# 退避阶梯：第一次标 8 小时，之后 4h -> 2h -> 1h，走完落到 45 分钟地板。
# 依据用户作息（约 08:00 开始用、20:30 后不用）：20:00 判耗尽 → 探测点落在
# 04:00（在睡，顺延）→ 08:00 → 10:00 → 11:00 → 之后每 45 分钟，正好卡在重置窗口上。
$LadderHours = @(8, 4, 2, 1)
if ($env:CFST_QUOTA_LADDER_HOURS) {
  $parsed = @($env:CFST_QUOTA_LADDER_HOURS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } |
              ForEach-Object { $v = 0; if ([int]::TryParse($_, [ref]$v) -and $v -gt 0) { $v } })
  if ($parsed.Count) { $LadderHours = $parsed }
}
$LadderFloorMin = 45
$pp = 0
if ([int]::TryParse($env:CFST_QUOTA_PROBE_FLOOR_MIN, [ref]$pp) -and $pp -ge 5) { $LadderFloorMin = $pp }
$RouteRetryMin = 30
$pp = 0
if ([int]::TryParse($env:CFST_ROUTE_RETRY_MIN, [ref]$pp) -and $pp -ge 5) { $RouteRetryMin = $pp }

# shim 写的隧道失效信号判据：窗口秒数 + 达到几次才动作（一次不算，避免瞬时抖动误判整桶不可达）
$TunnelFailWindowSec = 180
$pp = 0
if ([int]::TryParse($env:CFST_TUNNEL_FAIL_WINDOW_SEC, [ref]$pp) -and $pp -ge 30) { $TunnelFailWindowSec = $pp }
$TunnelFailTrigger = 3
$pp = 0
if ([int]::TryParse($env:CFST_TUNNEL_FAIL_TRIGGER, [ref]$pp) -and $pp -ge 2) { $TunnelFailTrigger = $pp }

# 解析台账文本。坏行跳过（宁可少一条记录，也不要让守护起不来）。
function Parse-LedgerText([string]$Text) {
  $st = @{ entries = @{}; samples = @{} }
  foreach ($line in ($Text -split "`n")) {
    $t = $line.Trim()
    if (-not $t) { continue }
    $f = $t.Split('|')
    try {
      if ($f.Count -ge 6 -and $f[0] -eq 'E') {
        $st.entries[$f[1].ToLower()] = @{
          kind   = [string]$f[2].ToLower()
          until  = [long]$f[3]
          step   = [int]$f[4]
          marked = [long]$f[5]
          reason = [string]$(if ($f.Count -ge 7) { $f[6] } else { '' })
        }
      } elseif ($f.Count -ge 3 -and $f[0] -eq 'R') {
        $k = $f[1].ToLower()
        if (-not $st.samples.ContainsKey($k)) { $st.samples[$k] = @() }
        $st.samples[$k] = @($st.samples[$k]) + [long]$f[2]
      }
    } catch { }
  }
  return $st
}

function Read-Ledger {
  try {
    if (Test-Path $ledgerFile) {
      return Parse-LedgerText ([System.IO.File]::ReadAllText($ledgerFile, [Text.Encoding]::UTF8))
    }
  } catch { }
  return @{ entries = @{}; samples = @{} }
}

# 整文件重写（成员排序输出，便于 git diff / 人工核对）
function Write-Ledger($st) {
  $lines = @()
  foreach ($k in @($st.entries.Keys | Sort-Object)) {
    $e = $st.entries[$k]
    $safeReason = ('' + $e.reason) -replace '\|', '/'
    if ($safeReason.Length -gt 90) { $safeReason = $safeReason.Substring(0, 90) }
    $lines += ('E|{0}|{1}|{2}|{3}|{4}|{5}' -f $k, $e.kind, $e.until, $e.step, $e.marked, $safeReason)
  }
  foreach ($k in @($st.samples.Keys | Sort-Object)) {
    foreach ($s in @($st.samples[$k] | Select-Object -Last 5)) { $lines += ('R|{0}|{1}' -f $k, $s) }
  }
  try {
    [System.IO.File]::WriteAllText($ledgerFile, (($lines -join "`n") + "`n"), $utf8NoBom)
    # 记下"自己刚写的"时间戳：Sync-Ledger 只重读**别人**改过的文件，避免每次自写都重读一遍
    try { $script:LedgerMtime = (Get-Item $ledgerFile).LastWriteTime } catch { }
  } catch { }
}

# 台账可能被人工改过（`-Clear`、或运维直接编辑文件）。守护原先把台账锁在内存里，
# 外部改动会在下一次写入时被整文件覆盖回去 —— 2026-12-24 排障时就是这么被吞掉的。
# 现在每轮按 mtime 比对：只在文件真的被外部改过时重读，自写不会触发。
function Sync-Ledger($Ledger) {
  try {
    if (-not (Test-Path $ledgerFile)) { return $false }
    $mt = (Get-Item $ledgerFile).LastWriteTime
    if ($script:LedgerMtime -and $mt -eq $script:LedgerMtime) { return $false }
    $fresh = Read-Ledger
    $Ledger.entries = $fresh.entries
    $Ledger.samples = $fresh.samples
    $script:LedgerMtime = $mt
    Write-Log ("[LEDGER] 重读台账（外部改动）：成员 {0} 条" -f $Ledger.entries.Count)
    return $true
  } catch { return $false }
}

# 从恢复样本学"重置时刻"（本地小时，中位数）。样本不足 2 个返回 $null，退回阶梯。
function Get-ResetAnchorHour($st, [string]$Member) {
  if (-not $st.samples.ContainsKey($Member)) { return $null }
  $s = @($st.samples[$Member])
  if ($s.Count -lt 2) { return $null }
  $hours = @($s | ForEach-Object { ([DateTimeOffset]::FromUnixTimeSeconds([long]$_)).LocalDateTime.Hour } | Sort-Object)
  $mid = [int][Math]::Floor($hours.Count / 2)
  if (($hours.Count % 2) -eq 0 -and $hours.Count -gt 1) { return [double](($hours[$mid - 1] + $hours[$mid]) / 2) }
  return [double]$hours[$mid]
}

# 算下一次复探的 epoch 秒。
#   kind=route  → 固定 RouteRetryMin 分钟（这是链路问题，不该按天等）
#   kind=quota  → 学到锚点就睡到"锚点前 20 分钟"（最少等 45 分钟）；否则走阶梯
function Get-ProbeDueEpoch([string]$Kind, [long]$Now, [int]$Step, $AnchorHour) {
  if ($Kind -eq 'route') { return $Now + ([long]$RouteRetryMin * 60) }
  if ($null -ne $AnchorHour) {
    $local = ([DateTimeOffset]::FromUnixTimeSeconds($Now)).LocalDateTime
    $target = $local.Date.AddHours($AnchorHour).AddMinutes(-20)
    if ($target -le $local) { $target = $target.AddDays(1) }
    $due = ([DateTimeOffset]$target).ToUnixTimeSeconds()
    if ($due -lt ($Now + 2700)) { $due = $Now + 2700 }
    return $due
  }
  if ($Step -ge $LadderHours.Length) { return $Now + ([long]$LadderFloorMin * 60) }
  return $Now + ([long]$LadderHours[$Step] * 3600)
}

# 标记成员失效。kind=quota 只在"探针确实走了该桶隧道仍报额度错误"（可归因）时才允许调用；
# 不可归因的失败一律不记台账，否则就是把好桶拉黑（docs\bugs.md #15/#16 的教训）。
function Set-LedgerEntry($st, [string]$Member, [string]$Kind, [string]$Reason, [long]$Now) {
  $step = 0
  if ($st.entries.ContainsKey($Member)) { $step = [int]$st.entries[$Member].step }
  $anchor = $null
  if ($Kind -eq 'quota') { $anchor = Get-ResetAnchorHour $st $Member }
  $st.entries[$Member] = @{
    kind = $Kind; until = (Get-ProbeDueEpoch $Kind $Now $step $anchor)
    step = $step; marked = $Now; reason = $Reason
  }
  Write-Ledger $st
  return $st.entries[$Member]
}

# 复探仍失败：阶梯往后走一格。走得足够久仍没恢复，说明锚点可能已经变了 → 弃用锚点回到阶梯。
function Bump-LedgerEntry($st, [string]$Member, [long]$Now) {
  if (-not $st.entries.ContainsKey($Member)) { return }
  $e = $st.entries[$Member]
  $e.step = [int]$e.step + 1
  $anchor = $null
  if ($e.kind -eq 'quota' -and $e.step -lt ($LadderHours.Length + 2)) { $anchor = Get-ResetAnchorHour $st $Member }
  $e.until = Get-ProbeDueEpoch $e.kind $Now $e.step $anchor
  Write-Ledger $st
}

# 复探成功：删记录；quota 类另存一个恢复样本（这是唯一能反推重置时刻的数据）。
function Clear-LedgerEntry($st, [string]$Member, [long]$Now, [switch]$Sample) {
  $had = $false
  if ($st.entries.ContainsKey($Member)) { $st.entries.Remove($Member); $had = $true }
  if ($Sample) {
    if (-not $st.samples.ContainsKey($Member)) { $st.samples[$Member] = @() }
    $st.samples[$Member] = @(@($st.samples[$Member]) + $Now | Select-Object -Last 5)
  }
  Write-Ledger $st
  return $had
}

# 桶的出口 IP：池快照优先（Gen-Sub 刷新时实测，零成本），没有就现场问一次并记住。
# 只在归因这一刻用，不参与选桶（现场问一次最坏 20s，逐个候选问会把一次切桶拖死）。
function Get-KnownEgress([string]$Bucket) {
  if ($BucketEgress.ContainsKey($Bucket)) { return [string]$BucketEgress[$Bucket] }
  if ($script:EgressLive -and $script:EgressLive.ContainsKey($Bucket)) { return [string]$script:EgressLive[$Bucket] }
  $ip = ''
  try { $ip = Get-BucketEgress $Bucket } catch { }
  if (-not $script:EgressLive) { $script:EgressLive = @{} }
  $script:EgressLive[$Bucket] = $ip
  return $ip
}

# ============================================================================
# 记额度台账的唯一入口（2026-12-24，docs\bugs.md #22）
# ============================================================================
# 为什么不让调用方直接 Set-LedgerEntry 'quota'：quota 是 8h→4h→…→45min 的长冷却，
# 归因错一次就是把好出口锁半天。2026-12-24 两次都是这么来的：
#   * us      —— 10808 当时跑的不是 CFST-AUTO-mux，出口身份未知，却按桶名记了 16.1h；
#   * direct-v4 —— 人已经在手机热点上（proxy_mode 还没跟上），429 来自热点 NAT，
#                  那个 IP 重连就换，却按 8h 锁住了校园网唯一的兜底路 → [NO-EGRESS]。
# 规则：
#   1) 隧道桶先过身份闸门；身份不明只记 route（30min 复探），不记 quota。
#   2) 直连腿一律 route 短冷却（CGNAT/热点的出口会变，复探成本只是多撞一次 429）。
#   3) 能拿到出口 IP 就写进理由，并把**共用同一出口 IP 的其它桶**一并标记 ——
#      额度是按 IP 计的，桶名只是别名。
# ============================================================================
function Set-QuotaLedger($st, [string]$Member, [string]$Reason, [long]$Now, [switch]$DirectLeg) {
  if ($DirectLeg) {
    $e = Set-LedgerEntry $st $Member 'route' "直连出口额度错误（只给短冷却）：$Reason" $Now
    Write-Log ("[ATTR] {0} 按 route 记（直连出口会随重连更换，8h 阶梯只会把兜底路锁死）" -f $Member)
    return $e
  }
  $idn = Test-BucketIdentity $Member
  if (-not $idn.Ok) {
    $e = Set-LedgerEntry $st $Member 'route' "额度错误但$($idn.Reason)" $Now
    Write-Log ("[ATTR-SKIP] {0} 不记 quota 台账（会锁死其实还有额度的出口），改记 route {1}min：{2}" -f $Member, $RouteRetryMin, $idn.Reason)
    return $e
  }
  $eg = Get-KnownEgress $Member
  $text = $Reason
  if ($eg) { $text = "$Reason，出口 $eg" }
  $e = Set-LedgerEntry $st $Member 'quota' $text $Now
  if ($eg) {
    foreach ($peer in $BucketOrder) {
      if ($peer -eq $Member) { continue }
      # 只查已有缓存（池快照 / 本进程探过的），绝不在这里对未缓存的 peer 同步 curl——
      # 记一次台账最多可能连带 3 个 peer × 2 次 10s 探测，会把主循环直接拖死。
      $pe = ''
      if ($BucketEgress.ContainsKey($peer)) { $pe = [string]$BucketEgress[$peer] }
      elseif ($script:EgressLive -and $script:EgressLive.ContainsKey($peer)) { $pe = [string]$script:EgressLive[$peer] }
      if (-not $pe) { continue }
      if ($pe -eq $eg) {
        Set-LedgerEntry $st $peer 'quota' "与 $Member 共用出口 $eg" $Now | Out-Null
        Write-Log ("[LEDGER] {0} 与 {1} 共用出口 IP → 一并记 quota（额度按出口 IP 计，省一次白跑的切换）" -f $peer, $Member)
      }
    }
  }
  return $e
}

# 切换失败时"滚回哪个桶"。
# 为什么不能无条件回 $prev：2026-12-24 19:05 那次 `[ABORT] 切到 hk-a 失败…已回滚到 us`，
# 而 us 当时是个身份不明的 10808（内核跑的不是 CFST-AUTO-mux）——回滚等于把流量继续灌进
# 未知出口，紧接着的额度错误又按桶名记到 us 头上。回滚目标必须和切换目标过同一道身份闸门。
function Get-RollbackBucket([string]$Prev, $Ledger, [long]$Now, [string]$Exclude) {
  $idn = Test-BucketIdentity $Prev
  if ($idn.Ok) { return $Prev }
  $alt = Get-NextBucket $Exclude @{ } $Ledger $Now
  # Get-NextBucket 从 $Exclude 往后找，可能绕过更靠前的可用桶；这里只要"有身份"就行
  if (-not $alt) {
    $alt = @($BucketOrder | Where-Object { $_ -ne $Exclude -and $_ -ne $Prev -and (Test-BucketIdentity $_).Ok } |
             Select-Object -First 1)
  }
  if ($alt) {
    Write-Log ("[ROLLBACK] {0} 出口身份不明（{1}），改回滚到 {2}" -f $Prev, $idn.Reason, $alt)
    return $alt
  }
  Write-Log ("[WARN] 没有有身份的桶可回滚，仍回 {0}（{1}）——请尽快把 v2rayN 切回 CFST-AUTO-mux" -f $Prev, $idn.Reason)
  return $Prev
}

# 切换成功后，把"刚被判耗尽的旧桶"写进台账（2026-12-17 补）。
# 为什么必须写：成功切换的分支原来只清目标桶的旧记录，从不写 $Prev —— 于是刚报 429 的旧桶
# 在台账里仍是"健康"的：下一次换桶它还会被当成候选（按顺序轮回去），重启后这份知识也丢。
# 实测 2026-12-17 20:07 hk-a 耗尽切到 hk-b 后 ledger 为空，就是这个缺口。
# 归因门槛与预检一致：只有窗口内确实存在经该桶隧道的 opencode 连接（tunnel > 0）才可归因；
# 初始预检已把"纯直连"（tunnel=0 且 direct>0）拦去记直连腿，这里只兜"窗口内完全没有记录"
# （tunnel=0 且 direct=0）的不可归因情况——宁可不记，也不能把好桶拉黑（docs\bugs.md #16/#17）。
function Set-PrevBucketQuotaLedger($st, [string]$Member, $Pre, [long]$Now) {
  if (-not $Pre -or [int]$Pre.tunnel -le 0) { return $null }
  return (Set-QuotaLedger $st $Member ("归因确认：切换前窗口内经该桶隧道 {0} 条仍报额度耗尽" -f [int]$Pre.tunnel) $Now)
}

# 把 data\shim_recycle 的序号 +1，通知 shim 断开所有已建立连接（客户端会自动重连）。
# 为什么需要：shim 逐连接决定出口，切桶后老连接不会自己迁移——探针是新进程所以
# 看起来"切换成功"，而用户窗口的老连接还钉在旧出口上，继续复用同一个 429。
# 防抖：10 分钟内最多 3 次，避免真·日额度用完后无限重连；-Force 供人工排障切桶跳过频控。
function Invoke-ShimRecycle([string]$Reason, [switch]$Force) {
  if (-not $RecycleEnabled) {
    Write-Log '[RECYCLE] 已禁用（CFST_SHIM_RECYCLE=0），跳过回收'
    return $false
  }
  try {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $hist = @()
    if (Test-Path $recycleHistFile) {
      $hist = @(([System.IO.File]::ReadAllText($recycleHistFile)) -split "`n" |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ -match '^\d+$' } |
        ForEach-Object { [long]$_ } |
        Where-Object { ($now - $_) -le 600 -and ($now - $_) -ge 0 })
    }
    if (-not $Force -and $hist.Count -ge $RecycleMaxPer10Min) {
      Write-Log ("[RECYCLE] 10 分钟内已回收 {0} 次，跳过（{1}）" -f $hist.Count, $Reason)
      return $false
    }
    $seq = 0
    if (Test-Path $recycleFile) {
      $raw = ([System.IO.File]::ReadAllText($recycleFile)).Trim()
      if ($raw -match '^\d+$') { $seq = [int]$raw }
    }
    $seq++
    [System.IO.File]::WriteAllText($recycleFile, [string]$seq, $utf8NoBom)
    $hist += $now
    [System.IO.File]::WriteAllText($recycleHistFile, ($hist -join "`n"), $utf8NoBom)
    Write-Log ("[RECYCLE] 序号 -> {0}（{1}），shim 将在 5s 内断开已建立连接" -f $seq, $Reason)
    return $true
  } catch {
    Write-Log ("[WARN] 写回收序号失败：{0}" -f $_.Exception.Message)
    return $false
  }
}

# 成员是否被台账挡住（未过期的 quota / route 记录都算挡住）。
function Test-LedgerBlocked($Ledger, [string]$Member, [long]$Now) {
  if (-not $Ledger -or -not $Ledger.entries.ContainsKey($Member)) { return $false }
  return ([long]$Ledger.entries[$Member].until -gt $Now)
}

# 取下一个可用桶。排除项按可信度从高到低：
#   1) $Current 自己 —— 绝不返回。2026-12-16 实测：其余桶都在失败表里时，回绕会算出当前桶，
#      于是打出 [TRIGGER] 额度耗尽：hk-a -> hk-a 并"切换"到同一个出口——既不会带来新额度，
#      又白做一轮连接回收（约 30 次握手）+ 一次探针，还把 lastSwitchAt 刷新了。
#   2) 本轮已探针失败的 $Skip
#   3) CFST_QUOTA_SKIP_BUCKETS（人工 override，正常应留空）
#   4) 台账里未过期的 quota / route 记录 —— 这才是"自动学习"的部分，取代过去手工写死 us
#   5) **出口身份不明的桶**（见 Test-BucketIdentity）—— 切过去等于把流量灌进一个不知道是谁
#      的出口，烧完还归因不到人（2026-12-24 的 us 就是这么被连坐 16h 的）
# 没有候选时返回 $null，调用方进长冷却等额度刷新。
# **防死锁**：若候选只是被台账挡住，第二轮忽略台账重试；如果连身份都不明，第三轮才放行
# （宁可切到一个身份不明的出口也别"无处可切"静默停摆），且必须打警告。
function Get-NextBucket([string]$Current, [hashtable]$Skip, $Ledger, [long]$Now) {
  $idx = [Array]::IndexOf($BucketOrder, $Current)
  if ($idx -lt 0) { $idx = -1 }
  for ($pass = 1; $pass -le 3; $pass++) {
    for ($i = 1; $i -le $BucketOrder.Count; $i++) {
      $cand = $BucketOrder[($idx + $i) % $BucketOrder.Count]
      if ($cand -eq $Current) { continue }
      if ($SkipBuckets -contains $cand) { continue }
      if ($Skip -and $Skip.ContainsKey($cand)) { continue }
      # pass 1：台账挡住就跳过；pass 2：忽略台账、但仍守身份闸门；
      # pass 3：才允许身份不明的桶（原 `$pass -le 2` 让 pass 2 与 pass 1 完全一样，
      # 于是"只是被台账挡住"的桶永远等不到 pass 2 的复核，直接落到 pass 3 放行未知身份 us）。
      if ($pass -eq 1 -and (Test-LedgerBlocked $Ledger $cand $Now)) { continue }
      $idn = Test-BucketIdentity $cand
      if (-not $idn.Ok) {
        if ($pass -lt 3) {
          Write-Log ("[IDENT] 候选 {0} 出口身份不明，跳过：{1}" -f $cand, $idn.Reason)
          continue
        }
        Write-Log ("[WARN] 所有候选出口身份都不明，退回 {0}（{1}）——额度可能记在别人头上，请尽快把 v2rayN 切回 CFST-AUTO-mux" -f $cand, $idn.Reason)
      } elseif ($pass -eq 2) {
        Write-Log ("[WARN] 候选桶都在台账里，忽略台账重试 {0}（台账的 until 只是估计值）" -f $cand)
      }
      return $cand
    }
  }
  return $null
}

# 冷却时长：本轮还有没试过的桶 -> 30s 短冷却尽快轮到它；全试过了 -> 600s 长冷却等额度刷新。
# 只统计"真的还能当候选"的桶：排除跳过名单、本轮失败过、台账未过期、身份不明的；
# 否则台账锁住的桶/身份不明的 us 会让守护误以为还有候选，一直用 30s 短冷却空转。
function Get-AbortCooldown {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $untried = @($BucketOrder | Where-Object {
    ($SkipBuckets -notcontains $_) -and
    (-not $script:failedBuckets -or -not $script:failedBuckets.ContainsKey($_)) -and
    (-not (Test-LedgerBlocked $ledger $_ $now)) -and
    (Test-BucketIdentity $_).Ok
  }).Count
  $usable = @($BucketOrder | Where-Object { $SkipBuckets -notcontains $_ }).Count
  if ($untried -gt 1 -and $usable -gt 1) { return 30 }
  return $CooldownSec
}

function Test-TunnelInUse {
  # 只有明确 direct 才不动手；quota（热点：仅额度主机走隧道）仍要守住额度切换，
  # 所以这里保持"非 direct 就算在用"。读不到按"在用"处理（宁可多试一次，也别静默失效）。
  try {
    if (-not (Test-Path $modeFile)) { return $true }
    return (([System.IO.File]::ReadAllText($modeFile)).Trim().ToLower() -ne 'direct')
  } catch { return $true }
}

# 读取并归一化 data\proxy_mode；缺失/异常/非预期值返回 ''。
# 边沿触发调用方只在拿到有效模式时推进 lastObservedMode，避免一次读失败制造假边沿。
function Get-ProxyModeNow {
  try {
    if (Test-Path $modeFile) {
      $raw = ([System.IO.File]::ReadAllText($modeFile)).Trim().ToLower()
      if ($raw -eq 'direct' -or $raw -eq 'proxy' -or $raw -eq 'quota') { return $raw }
    }
  } catch { }
  return ''
}

# 以下三个函数取代了 2026-12-11 的 Test-HealthTracking 硬跳过：那个守卫在心跳因
# 切网抖动暂停时会把唯一的自救路径关掉（20:22 / 20:23 两次额度错误都只回收没切桶）。
# 现在的判据是"隧道口在不在监听 + 出口 IP 是谁 + 探针期间请求实际走了哪条路"。

# 该桶的本地隧道口在监听吗 —— 这是"能不能切过去"的硬判据（便宜且稳定）。
function Test-PortListening([int]$Port) {
  if (-not $Port) { return $false }
  try { return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) }
  catch { return $false }
}

# ============================================================================
# 桶身份闸门（2026-12-24 新增，docs\bugs.md #22）
# ============================================================================
# `us` 只是"v2rayN 的 10808 端口"的别名，它**不等于**我们的美国源站：10808 的出口由
# v2rayN 当时跑的配置决定。2026-12-24 就是这样：12:48:48 复探把 quota_active 切到 us，
# 12:48:57 心跳守卫当场判定"当前配置不是 mux"，之后 6.5 小时 opencode 流量一直被灌进
# 一个身份不明的 10808；19:04 的 3 条额度错误按**桶名**记到 us 头上 → 冷却 16.1h，
# 而真正耗尽的是你当时手选的别的节点。
# 判据（与心跳守卫同源，都读内核实际在跑的东西，不看台账不看 mtime）：
#   1) us      → binConfigs\config.json 的 remarks 必须是 CFST-AUTO-mux，且节点是 IPv4
#                （即我们那份整包配置）。不满足 = 出口身份不明。
#   2) xray 桶 → 配置由 Gen-Sub 自己生成，身份天然明确；但仍要求"出口 IP 问得出来"
#                （池里带 或 现场探一次），否则额度该记在谁头上无从得知。
# 身份不明时的纪律：**不把它当切换目标、不把额度错误按桶名拉黑**，只给 30min 短冷却，
# 宁可复探勤一点，也不要凭一次不可归因的 429 把好出口锁半天。
# ============================================================================
$script:UsKernelPath = $env:CFST_V2RAYN_CONFIG
if ([string]::IsNullOrWhiteSpace($script:UsKernelPath)) {
  $dbPath = $env:CFST_V2RAYN_DB
  if (-not [string]::IsNullOrWhiteSpace($dbPath)) {
    # <root>\guiConfigs\guiNDB.db -> <root>\binConfigs\config.json
    $script:UsKernelPath = Join-Path (Split-Path (Split-Path $dbPath -Parent) -Parent) 'binConfigs\config.json'
  }
}
$script:IdentityCache = @{}   # bucket -> @{ at=datetime; ok=bool; reason=string }

function Get-UsKernelRemarks {
  # 返回 @(remarks, 节点数)。读不到 / 解析失败返回 @('', -1)，调用方按"不确定"处理。
  try {
    if ([string]::IsNullOrWhiteSpace($script:UsKernelPath) -or -not (Test-Path $script:UsKernelPath)) { return @('', -1) }
    $raw = [System.IO.File]::ReadAllText($script:UsKernelPath, [Text.Encoding]::UTF8)
    $rem = ''
    $m = [regex]::Match($raw, '"remarks"\s*:\s*"([^"]*)"')
    if ($m.Success) { $rem = $m.Groups[1].Value }
    $n = ([regex]::Matches($raw, '"address"\s*:\s*"\d{1,3}(\.\d{1,3}){3}"')).Count
    return @($rem, $n)
  } catch { return @('', -1) }
}

function Test-BucketIdentity([string]$Bucket, [switch]$Force) {
  # 返回 @{ Ok=bool; Reason=string }。60 秒缓存：主循环 30s 一轮，切桶判定里可能连问几次。
  $b = ('' + $Bucket).ToLower()
  $now = Get-Date
  if (-not $Force -and $script:IdentityCache.ContainsKey($b)) {
    $c = $script:IdentityCache[$b]
    if (($now - $c.at).TotalSeconds -lt 60) { return $c }
  }
  $r = @{ Ok = $true; Reason = ''; at = $now }
  if ($b -eq 'us') {
    $k = Get-UsKernelRemarks
    if ([int]$k[1] -lt 0) {
      # 读不到内核配置：不下"身份不明"的结论（宁可照旧跑），只是别拿它当强证据
      $r.Ok = $true; $r.Reason = '读不到 binConfigs，按旧行为放行'
    } elseif ($k[0] -ne 'CFST-AUTO-mux') {
      $r.Ok = $false
      $r.Reason = ("v2rayN 内核跑的是 '{0}'（不是 CFST-AUTO-mux），10808 的出口身份不明" -f $(if ($k[0]) { $k[0] } else { '无 remarks' }))
    } elseif ([int]$k[1] -lt 1) {
      $r.Ok = $false; $r.Reason = 'CFST-AUTO-mux 里一个节点都没有'
    } else {
      $r.Ok = $true; $r.Reason = ("内核=CFST-AUTO-mux（{0} 个 IPv4 节点）" -f [int]$k[1])
    }
  } else {
    # xray 桶：配置是我们自己生成的，身份明确；出口 IP 留给归因那一步再实测。
    $r.Ok = $true; $r.Reason = '本地 xray 配置自带身份'
  }
  $script:IdentityCache[$b] = $r
  return $r
}

# 该桶的出口 IP 是谁。直接 curl 走那个隧道口问 cloudflare，不依赖心跳、也不依赖
# opencode 额度。**两次各 10 秒**：一次抖动就否掉整个候选是错的——2026-12-13 20:41:59
# 就这么把当时其实可用的 hk-a 误判成"取不到出口 IP"而 [ABORT]。
# 取不到只降级成警告，真正的判定交给探针之后的 shim 日志归因。
function Get-BucketEgress([string]$Bucket) {
  $port = $BucketPorts[$Bucket]
  if (-not $port) { return '' }
  for ($try = 1; $try -le 2; $try++) {
    try {
      $txt = & curl.exe --proxy ('http://127.0.0.1:{0}' -f $port) --max-time 10 -s `
            https://www.cloudflare.com/cdn-cgi/trace 2>$null
      $line = @($txt | Where-Object { $_ -like 'ip=*' } | Select-Object -First 1)
      if ($line) { return (([string]$line) -replace '^ip=', '').Trim() }
    } catch { }
  }
  return ''
}

# 窗口内 opencode.ai 的连接实际走了哪条路（读 shim 日志，不猜）。
# 用于判断探针结果能不能归因到目标桶：闸门/熔断把连接推去直连时，
# 429 是直连出口的额度，不能算到目标桶头上。
# 统计某个桶在 Since 之后的实际去向。**分类看连接的最终出口，不看它尝试过什么**：
#   [CONNECT] ... [proxy]        隧道尝试
#   [FIRSTBYTE-DIRECT]           额度主机同桶重试仍失败 → 最终走了直连
#   [FIRSTBYTE] ... → 直连重试    普通主机立即改道直连
#   [FIRSTBYTE-RETRY] ...成功     回到隧道
#   [NO-EGRESS]                  隧道失败且按台账不允许兜底 → 快速失败（既不是隧道也不是直连）
# 为什么必须这样（2026-12-17 修正）：原先只认 [proxy] 和几个 *->direct 标记，
# [FIRSTBYTE-DIRECT] 谁都不算，于是"先试隧道、再偷偷改道直连"的那条连接被记成**经隧道**，
# 它拿到的 429 就归因到了隧道桶 → 把好桶拉黑。这正是 docs\bugs.md #16/#18 的原始成因，
# 当时修了 shim 却忘了同步这个判据函数。
function Get-ShimPathSince([datetime]$Since, [string]$Bucket) {
  $r = @{ tunnel = 0; direct = 0; refused = 0; members = @() }
  try {
    if (-not (Test-Path $shimLogFile)) { return $r }
    # 窗口内可能有很多连接，400 行在繁忙时段会截断（探针期间就几十行），放宽到 1200
    $lines = Get-Content $shimLogFile -Encoding UTF8 -Tail 1200 -ErrorAction SilentlyContinue
    $tunnelTry = 0        # 出现过 [proxy] 尝试的连接数
    $toDirect = 0         # 其中"最终改道直连"的连接数（要从前一项里扣掉）
    $directOnly = 0       # 一开始就没走隧道的直连（[gate->direct] / [break->direct] / [direct] / [quota->direct]）
    foreach ($l in $lines) {
      if ($l -notmatch 'opencode\.ai:443') { continue }
      $m = [regex]::Match($l, '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})')
      if (-not $m.Success) { continue }
      try { $ts = [datetime]::ParseExact($m.Groups[1].Value, 'yyyy-MM-dd HH:mm:ss', $null) }
      catch { continue }
      if ($ts -lt $Since) { continue }
      if ($l -notmatch ('bucket=' + [regex]::Escape($Bucket))) { continue }
      # 顺序很重要：FIRSTBYTE* 必须先判，因为它们也带 bucket=，但语义是"改道"，不是"新连接"
      if ($l -match '\[FIRSTBYTE-DIRECT\]' -or $l -match '\[FIRSTBYTE\].*直连重试') {
        $toDirect += 1
        $mm = [regex]::Match($l, 'member=(direct-v[46])')
        if ($mm.Success -and ($r.members -notcontains $mm.Groups[1].Value)) { $r.members += $mm.Groups[1].Value }
        continue
      }
      if ($l -match '\[NO-EGRESS\]') { $r.refused += 1; continue }
      if ($l -match '\[gate->direct\]|\[break->direct\]|\[direct\]|\[fallback->direct\]|\[quota->direct\]') {
        $directOnly += 1
        $mm = [regex]::Match($l, 'member=(direct-v[46])')
        if ($mm.Success -and ($r.members -notcontains $mm.Groups[1].Value)) { $r.members += $mm.Groups[1].Value }
        continue
      }
      if ($l -match '\[proxy\]|\[direct->proxy\]') { $tunnelTry += 1; continue }
    }
    # 只有"先试隧道后改道"的那部分要扣；本来就直连的（gate/break）从没算过隧道，不能重复扣
    $r.tunnel = [Math]::Max(0, $tunnelTry - $toDirect)
    $r.direct = $toDirect + $directOnly
  } catch { }
  return $r
}

# 心跳是否正在「测这个桶」（只用来打警告，不再当跳过切换的理由）
function Test-HealthTracking([string]$Bucket) {
  try {
    if (-not (Test-Path $healthFile)) { return $false }
    $parts = ([System.IO.File]::ReadAllText($healthFile)).Trim() -split '\s+'
    if ($parts.Count -lt 6) { return $false }
    $epoch = [long]$parts[0]
    $state = $parts[4]
    $hbucket = $parts[5]
    if (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $epoch) -gt 600) { return $false }
    return ($state -eq 'running' -and $hbucket -eq $Bucket)
  } catch { return $false }
}

# ---- 本地 xray 桶隧道：委托给 Start-TunnelHK.ps1 -Ensure（幂等：配置一致时零成本返回）----
# 2026-12-17 改成委托。原先这里只判断"端口在监听就不重启"——那个约束本身是对的
# （2026-12-13 踩过：顺手重启把会话推倒重来，紧跟的探针撞上冷启动首字节超时，
# 日志连着三条 `[FIRSTBYTE] 隧道 5s 无响应 → 直连重试`，于是把好桶误判成"额度耗尽"），
# 但它看不见"端口在听、跑的却是 5 小时前的配置"——那正是 docs\bugs.md #17 的成因。
# 判据统一到 -Ensure：心跳与额度守护问同一个问题，只允许有一个答案。
function Ensure-HkTunnel([string]$Bucket) {
  $script = Join-Path $PSScriptRoot 'Start-TunnelHK.ps1'
  if (-not (Test-Path $script)) {
    Write-Log '[WARN] 找不到 Start-TunnelHK.ps1，无法确保额度桶隧道为最新配置'
    return $false
  }
  try {
    $p = Start-Process -FilePath 'powershell.exe' `
      -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" -Ensure') `
      -WindowStyle Hidden -PassThru
    # Ensure 在"无需重载"时几秒就返回；需要重载时内部含 xray 自检 + 等端口，给 90s 上限
    if (-not $p.WaitForExit(90000)) {
      try { $p.Kill() } catch { }
      Write-Log '[WARN] 额度桶隧道 Ensure 超时（90s）'
      return $false
    }
    if ($p.ExitCode -ne 0) {
      Write-Log ("[WARN] 额度桶隧道 Ensure 退出码 {0}" -f $p.ExitCode)
      return $false
    }
    return $true
  } catch {
    Write-Log ("[WARN] Ensure 额度桶隧道失败：{0}" -f $_.Exception.Message)
    return $false
  }
}

# ---- 探针：一条真实的最小模型请求。走 shim，因此自然使用刚切过去的桶 ----
# 定位 opencode 启动器：npm 装的是 opencode.cmd / opencode.ps1 两个 shim，
# PATH 里没有 opencode.exe。允许 CFST_OPENCODE_EXE 显式覆盖。
function Resolve-OpenCodeLauncher {
  if ($env:CFST_OPENCODE_EXE -and (Test-Path $env:CFST_OPENCODE_EXE)) { return $env:CFST_OPENCODE_EXE }
  $g = Get-Command 'opencode' -ErrorAction SilentlyContinue
  if ($g -and $g.Source) {
    $base = $g.Source -replace '\.(ps1|cmd|bat|exe)$', ''
    foreach ($ext in @('.exe', '.cmd', '.bat', '.ps1')) {
      if (Test-Path ($base + $ext)) { return ($base + $ext) }
    }
  }
  $w = $null
  try { $w = (where.exe opencode.cmd 2>$null | Select-Object -First 1) } catch { }
  if ($w -and (Test-Path $w)) { return $w }
  return ''
}

function Invoke-QuotaProbe {
  $launcher = Resolve-OpenCodeLauncher
  if (-not $launcher) {
    return @{ Ok = $false; Reason = '找不到 opencode 启动器（可设 CFST_OPENCODE_EXE）' }
  }
  $tag = [guid]::NewGuid().ToString('N')
  $outFile = Join-Path ([System.IO.Path]::GetTempPath()) "cfst_quota_probe_$tag.out"
  $errFile = "$outFile.err"
  # 提示词只有一个词，参数里没有空格，避免 PS 5.1 的 ArgumentList 引号坑
  $probeArgs = "run --standalone -m $Model OK"
  $ext = [System.IO.Path]::GetExtension($launcher).ToLower()
  try {
    if ($ext -eq '.ps1') {
      $p = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList ("-NoProfile -ExecutionPolicy Bypass -File `"$launcher`" $probeArgs") `
        -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    } else {
      $p = Start-Process -FilePath $launcher -ArgumentList $probeArgs `
        -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    }
    if (-not $p.WaitForExit($ProbeTimeout * 1000)) {
      try { $p.Kill() } catch { }
      return @{ Ok = $false; Reason = "探针超时 ${ProbeTimeout}s" }
    }
    # PS 5.1 下 Start-Process 启动 .cmd shim 时 ExitCode 常常取不到（实测为 $null），
    # 所以判据以**输出内容**为准：stdout 有模型回复且没有额度错误 = 成功。
    $stdout = ''
    $stderr = ''
    try { $stdout = (Get-Content $outFile -Raw -ErrorAction SilentlyContinue) } catch { }
    try { $stderr = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue) } catch { }
    $text = "$stdout $stderr"
    if ($text -match 'Free usage limit reached|AI\.Error\.QuotaExceeded') {
      return @{ Ok = $false; Reason = '新桶仍然报额度耗尽' }
    }
    $reply = ($stdout -replace '\s+', ' ').Trim()
    if ($reply.Length -eq 0) {
      $snip = ($text -replace '\s+', ' ').Trim()
      if ($snip.Length -gt 200) { $snip = $snip.Substring(0, 200) }
      return @{ Ok = $false; Reason = "无模型回复（exit=$($p.ExitCode)）：$snip" }
    }
    return @{ Ok = $true; Reason = '探针成功' }
  } catch {
    return @{ Ok = $false; Reason = $_.Exception.Message }
  } finally {
    Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
  }
}

# ---- 日志增量读取 ----
# 返回 @{ Matched=bool; Offset=int; Pending=string }
function Read-LogDelta {
  param([string]$Path, [long]$Offset, [string]$Pending)
  if (-not (Test-Path $Path)) { return @{ Matched = $false; Offset = 0; Pending = '' } }
  $len = (Get-Item $Path).Length
  if ($len -lt $Offset) {
    # 文件被轮转/截断：从头读，并丢弃半行
    $Offset = 0
    $Pending = ''
  }
  if ($len -eq $Offset) { return @{ Matched = $false; Offset = $Offset; Pending = $Pending } }

  $matched = $false
  $fs = $null
  try {
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    [void]$fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] ($len - $Offset)
    $read = $fs.Read($buf, 0, $buf.Length)
    if ($read -gt 0) {
      $text = $Pending + [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
      $lines = $text -split "`n"
      # 最后一段可能是不完整的行，留到下次
      $Pending = $lines[$lines.Count - 1]
      if ($lines.Count -gt 1) {
        $complete = ($lines[0..($lines.Count - 2)] -join "`n")
        if ($complete -match 'Free usage limit reached|AI\.Error\.QuotaExceeded') { $matched = $true }
      }
    }
    $Offset = $len
  } catch {
    # 读失败时不动 offset，下轮再试
  } finally {
    if ($fs) { try { $fs.Dispose() } catch { } }
  }
  return @{ Matched = $matched; Offset = $Offset; Pending = $Pending }
}

function Get-LogEnd([string]$Path) {
  if (Test-Path $Path) { return (Get-Item $Path).Length }
  return 0
}

# ---- 状态输出 ----
if ($Status) {
  Write-Host ''
  Write-Host ("日志     : {0}  exists={1}  size={2}" -f $OpenCodeLog, (Test-Path $OpenCodeLog), (Get-LogEnd $OpenCodeLog))
  $cur = Get-ActiveBucket
  Write-Host ("当前出口 : {0}  出口IP={1}  隧道口={2}" -f $cur, (Get-BucketEgress $cur), $BucketPorts[$cur])
  Write-Host ("池来源   : {0}" -f $(if ($script:PoolGen -gt 0) { "egress_pool.json gen=$($script:PoolGen)（$($script:PoolAgeSec)s 前）" } else { '（池不可用，退回 .env 推导）' }))
  Write-Host ("轮换顺序 : {0}" -f ($BucketOrder -join ' -> '))
  Write-Host ("热点偏好 : {0}" -f $(if ($HotspotPrefer) { '{0}（proxy_mode=quota 时对齐；回 proxy 时让位给更高优先级桶）' -f $HotspotPrefer } else { '(已禁用)' }))
  foreach ($b in $BucketOrder) {
    $idn = Test-BucketIdentity $b
    $mark = if ($idn.Ok) { '身份OK ' } else { '身份不明' }
    Write-Host ("   {0,-6} port={1,-6} owner={2,-8} {3} 出口={4}  {5}" -f `
        $b, $BucketPorts[$b], $BucketOwner[$b], $mark, $(if ($BucketEgress[$b]) { $BucketEgress[$b] } else { '(池内未测)' }), $idn.Reason)
  }
  Write-Host ("人工跳过 : {0}" -f $(if ($SkipBuckets.Count) { $SkipBuckets -join ', ' } else { '(无；正常情况下留空，由台账自动学习)' }))
  Write-Host ("退避阶梯 : {0} -> 地板 {1}min（route 固定 {2}min）" -f (($LadderHours | ForEach-Object { "${_}h" }) -join ' -> '), $LadderFloorMin, $RouteRetryMin)

  $led = Read-Ledger
  $nowE = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  if ($led.entries.Count) {
    Write-Host '台账     :'
    foreach ($k in @($led.entries.Keys | Sort-Object)) {
      $e = $led.entries[$k]
      $left = [long]$e.until - $nowE
      Write-Host ("   {0,-6} kind={1,-6} step={2} 距复探 {3}min  原因={4}" -f $k, $e.kind, [int]$e.step, [int][Math]::Ceiling($left / 60), $e.reason)
    }
  } else {
    Write-Host '台账     : (空 —— 没有出口被判定耗尽/不可达)'
  }
  if ($led.samples.Count) {
    Write-Host '重置锚点  :'
    foreach ($k in @($led.samples.Keys | Sort-Object)) {
      $a = Get-ResetAnchorHour $led $k
      $cnt = @($led.samples[$k]).Count
      Write-Host ("   {0,-6} 样本 {1} 个，锚点={2}" -f $k, $cnt, $(if ($null -ne $a) { '{0:0.#} 时' -f $a } else { '样本不足（需 ≥2）' }))
    }
  }
  if (Test-Path $tunnelFailFile) {
    $tf = @(([System.IO.File]::ReadAllText($tunnelFailFile, [Text.Encoding]::UTF8)) -split "`n" | Where-Object { $_.Trim() })
    Write-Host ("隧道失效 : data\tunnel_fail 共 $($tf.Count) 条，阈值 = ${TunnelFailWindowSec}s 内 ${TunnelFailTrigger} 次")
  }
  Write-Host ("proxy模式: {0}" -f $(try { ([System.IO.File]::ReadAllText($modeFile)).Trim() } catch { '?' }))
  Write-Host ("回收序号 : {0}" -f $(if (Test-Path $recycleFile) { ([System.IO.File]::ReadAllText($recycleFile)).Trim() } else { '(未创建)' }))
  Write-Host ("探针模型 : {0}（超时 {1}s）" -f $Model, $ProbeTimeout)
  Write-Host ("间隔     : {0}s  香港隧道启用: {1}  阿里云隧道启用: {2}" -f $Interval, $HkEnabled, $AliEnabled)
  exit 0
}

# ---- 人工干预（2026-12-24 新增）----
# 排障时不该直接手改 data\quota_active / data\egress_ledger：改错了不留日志、也不自证。
# 这两个开关与自动路径共用同一批函数（同一道身份闸门、同一条回收链路），差别只是"由人触发"。
# 都不抢单实例互斥：守护在跑时也允许干预，改完靠台账 mtime 同步生效（见 Sync-Ledger）。
if ($Clear) {
  $led = Read-Ledger
  $target = $Clear.Trim().ToLower()
  $names = @($target)
  if ($target -eq 'all') { $names = @($led.entries.Keys) }
  $cleared = @()
  foreach ($n in $names) {
    if ($led.entries.ContainsKey($n)) {
      Clear-LedgerEntry $led $n ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) | Out-Null
      $cleared += $n
      Write-Host ("[CLEAR] 已清掉 {0} 的台账记录" -f $n)
      Write-Log ("[CLEAR] 人工清台账：{0}" -f $n)
    } else {
      Write-Host ("[CLEAR] {0} 不在台账里（无操作）" -f $n)
    }
  }
  # 只有真清掉了东西才发回收：回收会断开所有已建立连接，白做一次等于打扰用户正在跑的回答
  if ($cleared.Count) {
    Invoke-ShimRecycle "人工清台账 $($cleared -join ',')" | Out-Null
    Write-Host ("[CLEAR] 已发回收序号，让老连接重读台账（清掉 {0} 条）" -f $cleared.Count)
  } else {
    Write-Host '[CLEAR] 没有匹配的记录，未发回收序号'
  }
  Write-Host '[CLEAR] 守护在跑的话会在下一轮按 mtime 重读台账，不必重启'
  exit 0
}

if ($SwitchBucket) {
  $b = $SwitchBucket.Trim().ToLower()
  if ($BucketOrder -notcontains $b) {
    Write-Host ("[FAIL] 未知桶 '{0}'，可选：{1}" -f $b, ($BucketOrder -join ' / '))
    exit 1
  }
  $idn = Test-BucketIdentity $b
  if (-not $idn.Ok) { Write-Host ("[WARN] 该桶出口身份不明：{0}" -f $idn.Reason) }
  $port = [int]$BucketPorts[$b]
  if ($b -ne 'us') { Ensure-HkTunnel $b | Out-Null }
  if (-not (Test-PortListening $port)) {
    Write-Host ("[FAIL] 桶 {0} 的隧道口 {1} 没在监听（Ensure 之后仍没起）" -f $b, $port)
    exit 1
  }
  $eg = Get-BucketEgress $b
  Set-ActiveBucket $b
  Write-Host ("[SWITCH] data\quota_active = {0}  出口={1}  隧道口={2}" -f $b, $(if ($eg) { $eg } else { '(取不到)' }), $port)
  Write-Log ("[MANUAL] 人工切桶 -> {0}（出口 {1}，身份={2}）" -f $b, $(if ($eg) { $eg } else { '?' }), $(if ($idn.Ok) { 'ok' } else { $idn.Reason }))
  # 人工排障可能连续切桶：跳过 10 分钟 3 次频控，确保每次都让老连接重读新出口。
  Invoke-ShimRecycle "人工切桶到 $b" -Force | Out-Null
  Write-Host '[SWITCH] 心跳下一轮会跟上新桶并重写 tunnel_health；随后核对 data\shim_proxy.log 的 [proxy] bucket='
  exit 0
}

# ---- 功能开关 ----
if ($env:CFST_QUOTA_WATCH -eq '0') {
  Write-Host '[OK] CFST_QUOTA_WATCH=0，额度守护未启用'
  exit 0
}

# ---- 单实例 ----
$mutex = New-Object System.Threading.Mutex($false, 'Local\CFST-QuotaWatch')
$hasHandle = $false
try {
  $hasHandle = $mutex.WaitOne(0, $false)
} catch [System.Threading.AbandonedMutexException] {
  $hasHandle = $true
}
if (-not $hasHandle) {
  Write-Log '[SKIP] 已有额度守护实例在运行'
  exit 0
}

# 启动时把偏移置到文件末尾：历史额度错误（可能是几天前的）不该立刻触发切换
$offset = Get-LogEnd $OpenCodeLog
$pending = ''
$lastSwitchAt = [datetime]::MinValue
$lastAbortAt = [datetime]::MinValue

# 本轮探针失败过的桶。切到别的桶成功、或有人手动改 quota_active 时清空，重新给每个桶机会。
$failedBuckets = @{}
# 持久台账（跨重启有效）：哪个出口在什么时候被判定 quota（额度耗尽）/ route（链路不可达）
$ledger = Read-Ledger
try { $script:LedgerMtime = (Get-Item $ledgerFile).LastWriteTime } catch { $script:LedgerMtime = $null }
$lastBucketObserved = Get-ActiveBucket
# 模式边沿触发基线：启动时记录当前 proxy_mode，之后只在真实边沿触发偏好对齐/回切。
$script:lastObservedMode = Get-ProxyModeNow
$anchorText = @{}
foreach ($k in @($ledger.samples.Keys)) { $anchorText[$k] = Get-ResetAnchorHour $ledger $k }
$ladderText = (@($LadderHours | ForEach-Object { [string]$_ + 'h' }) -join '>') + '>' + [string]$LadderFloorMin + 'm'
Write-Log ("[START] interval=${Interval}s model=$Model probe_timeout=${ProbeTimeout}s bucket=$(Get-ActiveBucket) pool_gen=$($script:PoolGen) age=$($script:PoolAgeSec)s order=$($BucketOrder -join '>') skip=$(if ($SkipBuckets.Count) { $SkipBuckets -join ',' } else { '-' }) ledger=$($ledger.entries.Count) ladder=$ladderText log=$OpenCodeLog offset=$offset")
if ($ledger.entries.Count) {
  foreach ($k in @($ledger.entries.Keys | Sort-Object)) {
    $e = $ledger.entries[$k]
    Write-Log ("[LEDGER] {0} kind={1} step={2} 复探剩 {3}min 原因={4}" -f $k, $e.kind, $e.step, [int](([long]$e.until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / 60), $e.reason)
  }
}

# ---------------------------------------------------------------------------
# 台账驱动的复探与自愈（2026-12-17 新增）
# ---------------------------------------------------------------------------
# 三类动作严格分成本，绝不混用：
#   route（链路不可达）→ 只做零成本连通性检查（端口 + cloudflare trace），不发模型请求
#   quota（额度耗尽）  → 必须花 1 次真实请求，且必须确认这条请求**走了隧道**，否则测不出额度
#   自愈（-Ensure）    → 重载隧道实例，配置没变时零成本
# 为什么 quota 复探要临时切 quota_active：额度只在"出口成员"维度计，探针必须从那个出口出去
# 才有意义；而 shim 是按 data\quota_active 逐连接选出口的，所以复探必须真的把出口切过去。
# ---------------------------------------------------------------------------

# 直连腿（direct-v4 / direct-v6）的复探：quota 与 route 两类记录共用同一条路径。
# 不能靠"发一条模型请求"复探直连腿：proxy_mode=proxy 时 shim 根本不会把请求交给直连，
# 探测本身也就测不到那条出口的额度状态。所以这里只验证**可达性**并撤销记录，
# 额度状态交给下一次"来自直连出口的额度错误"重新学习——最多多误伤一次请求，
# 换来的是不需要在 .env 里人工写死 direct/us（docs\bugs.md #18）。
function Invoke-DirectLegRecheck([string]$Member, $Ledger, [long]$Now) {
  $fam = if ($Member -eq 'direct-v6') { '-6' } else { '-4' }
  $code = ''
  try {
    $code = (& curl.exe -sS $fam --noproxy '*' -o NUL -w '%{http_code}' --max-time 10 https://opencode.ai/ 2>&1)
  } catch { }
  if ("$code" -match '^[23]') {
    $kind = ''
    if ($Ledger.entries.ContainsKey($Member)) { $kind = ('' + $Ledger.entries[$Member].kind).ToLower() }
    Clear-LedgerEntry $Ledger $Member $Now | Out-Null
    Write-Log ("[RECHECK] {0} 直连腿可达（HTTP {1}）→ 撤销 {2} 记录；额度状态由下一次真实错误重新学习" -f $Member, $code, $(if ($kind) { $kind } else { '台账' }))
  } else {
    Bump-LedgerEntry $Ledger $Member $Now
    Write-Log ("[RECHECK] {0} 仍不可达（curl={1}）→ 保持屏蔽，阶梯 -> step={2}" -f $Member, $code, [int]$Ledger.entries[$Member].step)
  }
}

# route 记录复探：先看端口，没监听就自愈（HK）；仍不通才把阶梯往后推。
# 直连腿没有隧道端口，必须走可达性检查，否则会拿 port=0 去 Ensure-HkTunnel 并永远清不掉。
function Invoke-DueRouteRecheck([string]$Member, $Ledger, [long]$Now) {
  if ($Member -like 'direct-v*') {
    Invoke-DirectLegRecheck $Member $Ledger $Now
    return
  }
  $port = [int]$BucketPorts[$Member]
  if (-not (Test-PortListening $port)) {
    if ($Member -ne 'us') { Ensure-HkTunnel $Member | Out-Null; Start-Sleep -Seconds 2 }
  }
  if (-not (Test-PortListening $port)) {
    Bump-LedgerEntry $Ledger $Member $Now
    Write-Log ("[RECHECK] {0} 隧道口 {1} 仍未监听 → 阶梯 -> step={2}" -f $Member, $port, [int]$Ledger.entries[$Member].step)
    return
  }
  $eg = Get-BucketEgress $Member
  if ($eg) {
    Clear-LedgerEntry $Ledger $Member $Now | Out-Null
    Write-Log ("[RECHECK] {0} 链路已恢复（出口 {1}，端口 {2}）→ 撤销 route 记录" -f $Member, $eg, $port)
  } else {
    Bump-LedgerEntry $Ledger $Member $Now
    Write-Log ("[RECHECK] {0} 端口在听但问不到出口 IP → 阶梯 -> step={1}" -f $Member, [int]$Ledger.entries[$Member].step)
  }
}

# quota 记录复探：花 1 次请求；成功即删记录并存一个"恢复样本"（用于学出重置时刻）。
function Invoke-DueQuotaRecheck([string]$Member, $Ledger, [long]$Now) {
  # ---- 直连腿的复探走另一条路 ----
  if ($Member -like 'direct-v*') {
    Invoke-DirectLegRecheck $Member $Ledger $Now
    return
  }

  if (-not (Test-TunnelInUse)) {
    Write-Log '[RECHECK] proxy_mode=direct（隧道没在用）→ 跳过额度复探，不浪费请求'
    return
  }
  $port = [int]$BucketPorts[$Member]
  if (-not (Test-PortListening $port)) {
    Write-Log ("[RECHECK] {0} 隧道口 {1} 未监听 → 降级为 route 判定，不做无谓的模型请求" -f $Member, $port)
    Set-LedgerEntry $Ledger $Member 'route' '额度复探时发现隧道口未监听' $Now | Out-Null
    return
  }

  $wasActive = Get-ActiveBucket
  if ($wasActive -ne $Member) {
    if ($Member -ne 'us') { Ensure-HkTunnel $Member | Out-Null }
    Set-ActiveBucket $Member
    $script:lastBucketObserved = $Member
    Write-Log ("[RECHECK] 临时把 quota_active 切到 {0} 以便复探额度（原 {1}）" -f $Member, $wasActive)
    Start-Sleep -Seconds 3
  }

  $started = Get-Date
  $probe = Invoke-QuotaProbe
  # 探针自己会往 opencode 日志里写（可能带额度错误），把偏移推到末尾避免自我触发
  $script:offset = Get-LogEnd $OpenCodeLog
  $script:pending = ''
  $path = Get-ShimPathSince $started $Member

  if ($probe.Ok) {
    Clear-LedgerEntry $Ledger $Member $Now -Sample | Out-Null
    $anchor = Get-ResetAnchorHour $Ledger $Member
    $anchorDesc = if ($null -ne $anchor) { ('{0:0.#} 时' -f $anchor) } else { '样本不足（<2 次），继续走阶梯' }
    Write-Log ("[RECHECK] {0} 额度已恢复（经隧道 {1} 条）→ 撤销记录并保持为当前出口；重置锚点={2}" -f $Member, $path.tunnel, $anchorDesc)
    $script:lastSwitchAt = Get-Date
  } elseif ($path.tunnel -gt 0) {
    Bump-LedgerEntry $Ledger $Member $Now
    $waitMin = [int](([long]$Ledger.entries[$Member].until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / 60)
    Write-Log ("[RECHECK] {0} 仍耗尽（经隧道 {1} 条，可归因）→ step={2}，{3}min 后再探" -f $Member, $path.tunnel, [int]$Ledger.entries[$Member].step, $waitMin)
    if ($wasActive -ne $Member) {
      Set-ActiveBucket $wasActive
      $script:lastBucketObserved = $wasActive
    }
  } else {
    # 没走成隧道 → 这条 429 不能归因给该桶的额度，转 route 判定（避免把好桶越锁越久）
    Set-LedgerEntry $Ledger $Member 'route' '额度复探未走成隧道，转链路判定' $Now | Out-Null
    Write-Log ("[RECHECK] {0} 复探不可归因（经隧道 0 条）→ 转 route 台账，{1}min 后查链路" -f $Member, $RouteRetryMin)
    if ($wasActive -ne $Member) {
      Set-ActiveBucket $wasActive
      $script:lastBucketObserved = $wasActive
    }
  }
}

# 每 tick 最多处理一个到期成员：刚开机时可能有多个同时到期，连环探测既费请求也会反复切出口。
function Invoke-DueRecheck {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $due = @($ledger.entries.Keys | Where-Object { [long]$ledger.entries[$_].until -le $now } |
           Sort-Object { [long]$ledger.entries[$_].until })
  if (-not $due.Count) { return }
  $member = $due[0]
  $e = $ledger.entries[$member]
  Write-Log ("[RECHECK] 台账到期：{0} kind={1} step={2} 逾期 {3}s" -f $member, $e.kind, [int]$e.step, ($now - [long]$e.until))
  if (('' + $e.kind).ToLower() -eq 'route') { Invoke-DueRouteRecheck $member $ledger $now }
  else { Invoke-DueQuotaRecheck $member $ledger $now }
}

# 先重载隧道再复测，仍不通才记 route。
# 为什么先自愈而不是直接切桶：hk-a 与 hk-b 共用**同一份** xray_hk_config.json，
# 配置过期时两个桶一起烂——切桶是无效动作（2026-12-16 实测白烧了两轮）。
# us 桶不在这里重载：重载 v2rayN 归提权任务 CFST-Reload-Core（心跳已在管），两边同时
# 重启只会互相打断 mux 会话。
function Invoke-TunnelHeal([string]$Member, $Ledger, [long]$Now) {
  $port = [int]$BucketPorts[$Member]
  if ($Member -ne 'us') {
    Write-Log ("[HEAL] {0} 走 Start-TunnelHK -Ensure（配置没变则零成本）" -f $Member)
    Ensure-HkTunnel $Member | Out-Null
    Start-Sleep -Seconds 3
  }
  if (Test-PortListening $port) {
    $eg = Get-BucketEgress $Member
    if ($eg) {
      Clear-LedgerEntry $Ledger $Member $Now | Out-Null
      Write-Log ("[HEAL] {0} 重载后可用（出口 {1}）→ 不记台账；若仍报额度，那是额度问题不是链路问题" -f $Member, $eg)
      return $true
    }
  }
  Set-LedgerEntry $Ledger $Member 'route' "窗口内 ${TunnelFailTrigger} 次隧道失效且重载无效" $Now | Out-Null
  Write-Log ("[HEAL] {0} 重载后仍不可达 → 记 route 台账，{1}min 后复探，轮换会避开它" -f $Member, $RouteRetryMin)
  return $false
}

# 当前桶的隧道确认死了（重载无效、已记 route）→ 主动换到下一个还能用的桶。
# 为什么必须做（2026-12-24，docs\bugs.md #22）：原先这里只写 route 台账，**不换桶**——
# 守护只在"额度错误"时才动作。实测 us 从 12:51 起连续三次被判隧道不可达，6 小时没有出路，
# shim 反复 [NO-EGRESS]（隧道坏 + 直连被台账锁死），直到 19:04 真报额度错误才切走。
# 与额度切换的差别：**不发 quota 探针**（这是链路问题不是额度问题，探针要烧一次模型请求），
# 自证改成三条硬判据：目标桶身份有闸门 + 隧道口在监听 + 出口 IP 问得出来。
# 节流：两次"隧道死亡回退"至少隔 300s，避免全网抖动时在几个桶之间来回踢（每次都要重付握手）。
$script:lastRouteSwitch = [datetime]::MinValue
function Invoke-SwitchAfterDeadTunnel([string]$Dead, $Ledger, [long]$Now) {
  if (-not (Test-TunnelInUse)) { return $false }   # 直连模式下隧道本来就没在用，不该换
  if ((Get-Date) - $script:lastRouteSwitch -lt [timespan]::FromSeconds(300)) { return $false }
  $next = Get-NextBucket $Dead $script:failedBuckets $Ledger $Now
  if (-not $next) {
    Write-Log ("[ROUTE] 当前桶 {0} 隧道已死，但没有其它可用桶 → 保持不动，等 route 复探" -f $Dead)
    return $false
  }
  if ($next -ne 'us') { Ensure-HkTunnel $next | Out-Null }
  $port = [int]$BucketPorts[$next]
  if (-not (Test-PortListening $port)) {
    Write-Log ("[ROUTE] 候选 {0} 隧道口 {1} 仍没监听 → 不切，记 route 后复探" -f $next, $port)
    Set-LedgerEntry $Ledger $next 'route' '隧道死亡回退时端口未监听' $Now | Out-Null
    return $false
  }
  $eg = Get-BucketEgress $next
  if (-not $eg) {
    # 出口问不出来就把桶设成当前值，等于再制造一个"身份不明的 us"——不如不动
    Write-Log ("[ROUTE] 候选 {0} 取不到出口 IP → 不切（避免又造一个说不清出口的当前桶）" -f $next)
    return $false
  }
  Set-ActiveBucket $next
  $script:lastBucketObserved = $next
  $script:lastSwitchAt = Get-Date
  $script:lastRouteSwitch = Get-Date
  Write-Log ("[SWITCH-ROUTE] 隧道死亡自救：{0} -> {1}（出口 {2}，隧道口 {3}）。额度未判定，若随后仍报额度错误由额度路径接管" -f $Dead, $next, $eg, $port)
  Invoke-ShimRecycle "隧道死亡已切到 $next" | Out-Null
  return $true
}

# ============================================================================
# 热点/校园模式偏好桶（2026-12-25，docs\bugs.md #23）
# ============================================================================
# 只在“模式边沿”触发，模式稳定时绝不反复拉桶——否则校园手动 -SwitchBucket aliyun
# 或热点手动 -SwitchBucket hk-b 会在 30s/120s 后被守护强行拉回。
#   * 进入 quota（prev != quota -> quota）：只有额度主机走隧道，对齐到
#     CFST_HOTSPOT_PREFER_BUCKET（默认 aliyun）——单跳稳定，不需要校园网的 mux 心跳；
#     要求偏好桶身份 OK、未被台账挡住、端口在监听且出口可达，否则维持当前桶。
#   * quota -> proxy（回到校园）：若当前仍停在热点偏好桶上，切回顺序更靠前的可用桶，
#     避免一直粘在 aliyun 上；候选桶还必须 Get-BucketEgress 非空，防止端口在听但
#     出口不通的桶把健康桶顶掉。
# lastObservedMode 由守护启动时记录、主循环每轮更新；读不到/异常保持旧值，不造假边沿。
$script:lastHotspotNote = [datetime]::MinValue
function Write-HotspotNote([string]$Msg) {
  if (((Get-Date) - $script:lastHotspotNote).TotalSeconds -ge 600) {
    $script:lastHotspotNote = Get-Date
    Write-Log $Msg
  }
}

# 进入 quota 边沿：把当前桶对齐到热点偏好桶；返回是否实际切换。
# 偏好桶必须未被跳过、台账未挡、身份 OK、端口在监听且出口可达，否则维持当前桶。
function Invoke-HotspotEnterQuota($Ledger, [string]$Cur, [long]$Now) {
  if ($Cur -eq $HotspotPrefer) { return $false }
  if ($SkipBuckets -contains $HotspotPrefer) { return $false }
  if (Test-LedgerBlocked $Ledger $HotspotPrefer $Now) { return $false }
  if (-not (Test-BucketIdentity $HotspotPrefer).Ok) { return $false }
  $port = [int]$BucketPorts[$HotspotPrefer]
  if (-not $port) { return $false }
  # 端口没在听先拉起本地隧道，再复查监听状态。
  if (-not (Test-PortListening $port)) {
    if ($HotspotPrefer -ne 'us') { Ensure-HkTunnel $HotspotPrefer | Out-Null; Start-Sleep -Seconds 2 }
    if (-not (Test-PortListening $port)) {
      Write-HotspotNote ("[HOTSPOT] 偏好桶 {0} 隧道口 {1} 未监听 → 暂不切换（当前 {2}）" -f $HotspotPrefer, $port, $Cur)
      return $false
    }
  }
  if (-not (Get-BucketEgress $HotspotPrefer)) {
    Write-HotspotNote ("[HOTSPOT] 偏好桶 {0} 出口不可达 → 暂不切换（当前 {1}）" -f $HotspotPrefer, $Cur)
    return $false
  }
  Set-ActiveBucket $HotspotPrefer
  $script:lastBucketObserved = $HotspotPrefer
  $script:lastSwitchAt = Get-Date
  $script:failedBuckets.Clear()
  Write-Log ("[HOTSPOT] proxy_mode=quota → 对齐热点偏好桶 {0}（出口可达，端口 {1}），原桶 {2}" -f $HotspotPrefer, $port, $Cur)
  Invoke-ShimRecycle "热点模式对齐到 $HotspotPrefer" | Out-Null
  return $true
}

# quota -> proxy 边沿：若当前仍停在热点偏好桶，切回顺序更靠前的可用桶。
# 候选桶除端口监听外还必须 Get-BucketEgress 非空，避免坏桶把健康桶顶掉。
function Invoke-HotspotLeaveQuota($Ledger, [string]$Cur, [long]$Now) {
  if ($Cur -ne $HotspotPrefer) { return $false }
  $idx = [Array]::IndexOf($BucketOrder, $Cur)
  if ($idx -le 0) { return $false }
  $target = $null
  for ($i = 0; $i -lt $idx; $i++) {
    $cand = $BucketOrder[$i]
    if ($SkipBuckets -contains $cand) { continue }
    if (Test-LedgerBlocked $Ledger $cand $Now) { continue }
    if (-not (Test-BucketIdentity $cand).Ok) { continue }
    $cport = [int]$BucketPorts[$cand]
    if (-not $cport) { continue }
    if (-not (Test-PortListening $cport)) {
      if ($cand -ne 'us') { Ensure-HkTunnel $cand | Out-Null; Start-Sleep -Seconds 2 }
      if (-not (Test-PortListening $cport)) { continue }
    }
    # 端口在听不等于出口可用：必须实际拿到出口 IP 才允许回切，否则会把健康桶顶掉。
    if (-not (Get-BucketEgress $cand)) { continue }
    $target = $cand
    break
  }
  if (-not $target) {
    Write-HotspotNote ("[CAMPUS] proxy_mode=proxy，但当前桶 {0} 之前没有可用桶（台账/身份/端口/出口）→ 暂留 {0}" -f $Cur)
    return $false
  }
  Set-ActiveBucket $target
  $script:lastBucketObserved = $target
  $script:lastSwitchAt = Get-Date
  $script:failedBuckets.Clear()
  Write-Log ("[CAMPUS] proxy_mode=proxy → 离开热点偏好桶 {0}，切回更高优先级可用桶 {1}" -f $Cur, $target)
  Invoke-ShimRecycle "回校园切回 $target" | Out-Null
  return $true
}

# 模式边沿触发的偏好桶对齐/回切。传入 -Mode/-PrevMode 时由主循环负责推进
# lastObservedMode；只传 $Ledger 时自行读模式文件并推进，便于离线单测/兼容旧调用。
function Invoke-HotspotPreference($Ledger, [string]$Mode = '', [string]$PrevMode = '') {
  if (-not $PSBoundParameters.ContainsKey('Mode')) {
    $Mode = Get-ProxyModeNow
    if (-not $Mode) { return $false }
    $PrevMode = [string]$script:lastObservedMode
    $script:lastObservedMode = $Mode
  } elseif (-not $PSBoundParameters.ContainsKey('PrevMode')) {
    $PrevMode = [string]$script:lastObservedMode
  }
  # 无前态（首次观测/上次读取失败）或模式未变化：绝不再触发偏好动作。
  if (-not $Mode -or -not $PrevMode -or $PrevMode -eq $Mode) { return $false }
  if (-not $HotspotPrefer) { return $false }
  $cur = Get-ActiveBucket
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  if ($PrevMode -ne 'quota' -and $Mode -eq 'quota') {
    return (Invoke-HotspotEnterQuota $Ledger $cur $now)
  }
  if ($PrevMode -eq 'quota' -and $Mode -eq 'proxy') {
    return (Invoke-HotspotLeaveQuota $Ledger $cur $now)
  }
  return $false
}

# 消费 shim 写的隧道失效信号，把"路断了"尽早变成 route 判定，而不是等用户看到额度文案。
# 关键纪律：**这里绝不记 quota**。能拿到额度文案说明请求确实到达了网关（实测 -4 直连
# opencode.ai = 200/2.05s），那是"那个出口没额度"，与隧道无关——把两类混起来正是
# 2026-12-16 把好桶误判成耗尽的根源（docs\bugs.md #17）。
function Update-FromTunnelFail {
  if (-not (Test-Path $tunnelFailFile)) { return }
  try {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $lines = @(([System.IO.File]::ReadAllText($tunnelFailFile, [Text.Encoding]::UTF8)) -split "`n" |
               ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $count = @{}
    foreach ($l in $lines) {
      $f = $l.Split(' ')
      if ($f.Count -lt 2) { continue }
      $ts = [long]0
      if (-not [long]::TryParse($f[0], [ref]$ts)) { continue }
      $age = $now - $ts
      if ($age -gt $TunnelFailWindowSec -or $age -lt 0) { continue }
      $b = ('' + $f[1]).ToLower()
      if (-not $count.ContainsKey($b)) { $count[$b] = 0 }
      $count[$b] = $count[$b] + 1
    }
    if (-not $count.Count) { return }
    $active = Get-ActiveBucket
    foreach ($b in @($count.Keys)) {
      if ([int]$count[$b] -lt $TunnelFailTrigger) { continue }
      if ($b -ne $active) { continue }   # 切桶之后旧桶的信号已是历史噪声
      if ($ledger.entries.ContainsKey($b) -and ('' + $ledger.entries[$b].kind) -eq 'route' -and
          [long]$ledger.entries[$b].until -gt $now) {
        # 当前桶已有未过期的 route 记录：不重复自愈（每 30s 重跑 Ensure 只会刷日志），
        # 但仍要尝试换到下一个可用桶（内部 300s 节流）；否则当前桶坏掉只能干等复探。
        Invoke-SwitchAfterDeadTunnel $b $ledger $now | Out-Null
        continue
      }
      Write-Log ("[TRIGGER] 隧道不可达（非额度）：{0} 在 {1}s 窗口内失效 {2} 次 → 先自愈再判定" -f $b, $TunnelFailWindowSec, $count[$b])
      $healed = Invoke-TunnelHeal $b $ledger $now
      if (-not $healed) { Invoke-SwitchAfterDeadTunnel $b $ledger $now | Out-Null }
    }
  } catch { }
}

try {
  while ($true) {
    # 人工干预（-Clear / 直接编辑台账文件）先落地，再做本轮判定
    Sync-Ledger $ledger | Out-Null
    # 出口池按 mtime 重读（Gen-Sub 每 6h 重写一次）：换血后的成员/端口/实测出口必须跟上来，
    # 否则守护拿着昨天那份清单判定"这个桶身份不明"，本身就违反了铁律 9。
    try {
      if (Test-Path $poolFile) {
        $pmt = (Get-Item $poolFile).LastWriteTime
        if (-not $script:PoolMtime -or $pmt -ne $script:PoolMtime) {
          $script:PoolMtime = $pmt
          Load-EgressPool
          Write-Log ("[POOL] 重读出口池：gen={0} 成员={1}" -f $script:PoolGen, ($BucketOrder -join '>'))
        }
      }
    } catch { }
    # 热点/校园模式偏好桶：仅模式边沿触发（进入 quota 对齐偏好桶；quota->proxy 回切）。
    # 读不到/异常保持 lastObservedMode 不变，避免一次读失败制造假边沿把人工切桶拉回。
    $m = Get-ProxyModeNow
    if ($m) {
      $prevMode = [string]$script:lastObservedMode
      if ($prevMode -ne $m) {
        Invoke-HotspotPreference $ledger -Mode $m -PrevMode $prevMode | Out-Null
      }
      $script:lastObservedMode = $m
    }
    $delta = Read-LogDelta -Path $OpenCodeLog -Offset $offset -Pending $pending
    $offset = $delta.Offset
    $pending = $delta.Pending

    # 外部（手动）改了 quota_active：当作一次新的尝试，清空本轮失败记录
    $observed = Get-ActiveBucket
    if ($observed -ne $lastBucketObserved) {
      $failedBuckets.Clear()
      $lastBucketObserved = $observed
    }

    if ($delta.Matched) {
      # 本轮的回收理由；分支里赋值，链尾统一执行一次（避免重复回收）
      $recycleReason = $null
      if (-not (Test-TunnelInUse)) {
        Write-Log '[SKIP] 检测到额度耗尽，但 proxy_mode=direct（热点直连，不走隧道），不切换'
        $recycleReason = '直连模式下的额度错误'
      } elseif (((Get-Date) - $lastAbortAt).TotalSeconds -lt (Get-AbortCooldown)) {
        Write-Log ("[SKIP] 检测到额度耗尽，但探针失败冷却中（剩余 {0}s）" -f [int]((Get-AbortCooldown) - ((Get-Date) - $lastAbortAt).TotalSeconds))
      } elseif (((Get-Date) - $lastSwitchAt).TotalSeconds -lt 60) {
        Write-Log '[SKIP] 刚切换过（60s 内），忽略重复的额度错误'
      } else {
        $prev = Get-ActiveBucket
        $nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

        # ---- 归因预检（2026-12-17）----
        # 这条额度错误到底是谁的？如果最近 120 秒内**没有任何连接真正走过隧道**、只有
        # "最终改道直连"的记录，那 429 是直连出口的额度应答（实测校园网直连腿能到网关：
        # curl -4 https://opencode.ai/ = 200/2.05s），与隧道桶无关。此时正确动作是
        # **把直连腿记进台账**（shim 之后就会 [NO-EGRESS] 而不是继续伪装成额度错误），
        # 而不是换桶——换桶只会再烧约 30 次握手，且完全治不到病因（docs\bugs.md #17/#18）。
        $pre = Get-ShimPathSince ((Get-Date).AddSeconds(-120)) $prev
        if ($pre.tunnel -eq 0 -and $pre.direct -gt 0) {
          $members = @($pre.members)
          if (-not $members.Count) { $members = @('direct-v4') }
          foreach ($mm in $members) {
            # -DirectLeg：直连出口是 CGNAT/热点，IP 会变，只给 route 短冷却（30min）。
            # 2026-12-24 19:20 就是这条按 8h 阶梯锁住了 direct-v4，15 分钟后人回到校园网，
            # 隧道又刚好被判坏 → shim 只剩 [NO-EGRESS]，表现成"余额已用完"。
            Set-QuotaLedger $ledger $mm "窗口内 $($pre.direct) 条额度错误来自直连出口" $nowEpoch -DirectLeg | Out-Null
          }
          Write-Log ("[ATTR] 额度错误来自直连出口({0})：经隧道 0 条 / 走直连 {1} 条 → 记直连台账，不动隧道桶 {2}" -f ($members -join ','), $pre.direct, $prev)
          if ($pre.refused -gt 0) {
            Write-Log ("[ATTR] 另有 {0} 条连接已被 shim 直接拒绝（[NO-EGRESS]），说明保护已在生效" -f $pre.refused)
          }
          # 让老连接重读台账：它们当初是按"允许兜底直连"建立的，不切断就会继续撞 429
          $recycleReason = "直连出口已标记耗尽，断开旧连接让 shim 重新判定"
        } else {
        $next = Get-NextBucket $prev $failedBuckets $ledger $nowEpoch

        # 2026-12-13：这里原来直接 [SKIP]（心跳暂停时不切桶），结果把唯一的自救路径
        # 关掉了——切网抖动让心跳停在 paused，之后每次额度错误都只回收不切桶。
        # 现在照切，只是把归因从"看心跳"改成"看出口 IP + 核对 shim 日志"。
        if (-not (Test-HealthTracking $prev)) {
          Write-Log ("[WARN] 心跳未在测当前桶 {0}（配置不是 CFST-AUTO-mux 或心跳暂停），仍继续切换；探针结果按 shim 日志归因" -f $prev)
        }

        if (-not $next) {
          # 没有可切的桶：要么都被 CFST_QUOTA_SKIP_BUCKETS 排除，要么本轮都探针失败。
          # 清空失败记录并进长冷却（额度可能按天刷新，过会儿从头再试）。
          # 这里**不再触发连接回收**（2026-12-16）：出口没发生任何变化，断开重连只是把约 30 次
          # TLS 握手再烧一遍——而"回收"的意义只在于让老连接离开旧出口。
          $skipped = @($BucketOrder | Where-Object { $SkipBuckets -contains $_ })
          $failed  = @($BucketOrder | Where-Object { $failedBuckets.ContainsKey($_) -and $SkipBuckets -notcontains $_ })
          $failedBuckets.Clear()
          $lastAbortAt = Get-Date
          Write-Log ("[ABORT] 没有可切的桶（跳过名单={0} 本轮失败={1} 当前={2}），清空失败记录，冷却 {3}s 后从头再试；出口未变，不做连接回收" -f `
            $(if ($skipped.Count) { $skipped -join ',' } else { '-' }), $(if ($failed.Count) { $failed -join ',' } else { '-' }), $prev, $CooldownSec)
          $recycleReason = $null
        } else {
          Write-Log ("[TRIGGER] 额度耗尽：{0} -> {1}，开始切换" -f $prev, $next)
          # 硬判据：目标桶的隧道口必须在监听。出口 IP 拿不到只降级为警告
          # （Get-BucketEgress 已重试 2 次），最终由探针之后的 shim 日志归因定生死。
          $nextPort = [int]$BucketPorts[$next]
          if (-not (Test-PortListening $nextPort)) {
            # 先自救一次再判死：隧道口没监听常常只是本地 xray 没跟上换血（docs\bugs.md #17），
            # 直接拉黑 30 分钟会让"其实一分钟就能恢复"的问题变成"整个出口不可用"。
            if ($next -ne 'us') {
              Write-Log ("[HEAL] 桶 {0} 隧道口 {1} 未监听，先 Ensure 本地 xray 隧道再复判" -f $next, $nextPort)
              Ensure-HkTunnel $next | Out-Null
              Start-Sleep -Seconds 2
            }
          }
          if (-not (Test-PortListening $nextPort)) {
            $failedBuckets[$next] = Get-Date
            $lastAbortAt = Get-Date
            Set-LedgerEntry $ledger $next 'route' '隧道口未监听' $nowEpoch | Out-Null
            Write-Log ("[ABORT] 桶 {0} 的隧道口 {1} 没在监听（Ensure 后仍未监听），记 route 台账，{2}min 后复探，本轮冷却 {3}s" -f `
              $next, $nextPort, $RouteRetryMin, (Get-AbortCooldown))
            $recycleReason = "目标桶 $next 隧道口未监听"
          } else {
            $nextEgress = Get-BucketEgress $next
            if ($nextEgress) {
              Write-Log ("[EGRESS] 桶 {0} 出口 = {1}（隧道口 {2}）" -f $next, $nextEgress, $nextPort)
            } else {
              Write-Log ("[WARN] 桶 {0} 取不到出口 IP（隧道口 {1} 在监听），仍继续切换，靠 shim 日志归因" -f $next, $nextPort)
            }

            if ($next -ne 'us') {
              $tunnelOk = Ensure-HkTunnel $next
              if (-not $tunnelOk) { Write-Log ("[WARN] 本地 xray 隧道不可用，仍尝试 {0}（探针会自证）" -f $next) }
            }

            Set-ActiveBucket $next
            $lastBucketObserved = $next
            Write-Log ("[SWITCH] data\quota_active = {0}（等待 3s 让 shim/心跳跟上）" -f $next)
            Start-Sleep -Seconds 3

            $probeStarted = Get-Date
            $probe = Invoke-QuotaProbe
            # 探针自身会写日志（可能包含额度错误），统一跳到文件末尾，避免自我触发
            $offset = Get-LogEnd $OpenCodeLog
            $pending = ''
            # 归因核对：探针期间 opencode.ai 到底走没走目标桶的隧道
            $path = Get-ShimPathSince $probeStarted $next
            $attributed = ($path.tunnel -gt 0)
            Write-Log ("[PATH] 探针期间 bucket={0} 经隧道 {1} 条 / 走直连 {2} 条" -f $next, $path.tunnel, $path.direct)

            if ($probe.Ok) {
              $lastSwitchAt = Get-Date
              $failedBuckets.Clear()
              # 这个桶能用 → 撤销它身上的台账记录（含之前被误判的情况），额度恢复即自动解禁
              if ($ledger.entries.ContainsKey($next)) {
                Clear-LedgerEntry $ledger $next $nowEpoch | Out-Null
                Write-Log ("[OK] 切到 {0} 成功，同时撤销它在台账里的记录" -f $next)
              }
              # 旧桶 $prev 刚报了 429 且切换成功 → 把旧桶记成 quota（2026-12-17 补，见函数注释）
              $prevEntry = Set-PrevBucketQuotaLedger $ledger $prev $pre $nowEpoch
              if ($prevEntry) {
                $prevWaitMin = [int](( [long]$prevEntry.until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / 60)
                Write-Log ("[LEDGER] 旧桶 {0} 记 quota 台账（经隧道 {1} 条/走直连 {2} 条，step={3}，{4}min 后复探）" -f `
                  $prev, [int]$pre.tunnel, [int]$pre.direct, $prevEntry.step, $prevWaitMin)
              } else {
                Write-Log ("[WARN] 旧桶 {0} 的额度错误归因证据不足（经隧道 {1} 条/走直连 {2} 条），不记台账" -f `
                  $prev, [int]$pre.tunnel, [int]$pre.direct)
              }
              Write-Log ("[OK] 切到 {0} 成功（{1}，出口 {2}）" -f $next, $probe.Reason, (Get-BucketEgress $next))
              $recycleReason = "已切到 $next，断开旧连接让它生效"
            } elseif (-not $attributed) {
              # 探针失败但请求根本没走到目标桶（闸门推了直连 / 熔断中）：
              # 这个 429 是直连出口的，**不能判目标桶额度死亡**，否则好桶会被永久拉黑
              # （docs\bugs.md #16/#17 的核心教训）。也不记 route —— 隧道口在监听、探针只是
              # 没走成隧道，多数是 shim 那侧的瞬时判定，记台账会把它锁 30 分钟，反而更糟。
              $rb = Get-RollbackBucket $prev $ledger $nowEpoch $next
              Set-ActiveBucket $rb
              $lastBucketObserved = $rb
              $lastAbortAt = Get-Date
              Write-Log ("[WARN] 切到 {0} 失败但不可归因（探针没走成隧道），不拉黑该桶、不记台账，回滚到 {1}，冷却 {2}s" -f $next, $rb, (Get-AbortCooldown))
              $recycleReason = "不可归因的额度错误，回滚到 $rb"
            } else {
              # 可归因的额度错误（确实经该桶隧道出去仍报额度）→ 记 quota 台账，按阶梯退避复探。
              # 这一步是把原来"只存在内存里、重启即忘"的失败知识持久化（docs\bugs.md #17）。
              # 但**先过身份闸门**（Set-QuotaLedger）：出口说不清的桶只给 30min 短冷却。
              $rb = Get-RollbackBucket $prev $ledger $nowEpoch $next
              Set-ActiveBucket $rb
              $lastBucketObserved = $rb
              $failedBuckets[$next] = Get-Date
              $lastAbortAt = Get-Date
              $entry = Set-QuotaLedger $ledger $next '探针经隧道仍报额度耗尽' $nowEpoch
              $waitMin = [int](( [long]$entry.until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / 60)
              Write-Log ("[ABORT] 切到 {0} 失败（{1}），已回滚到 {2}，冷却 {3}s；记 {4} 台账 step={5}，{6}min 后复探" -f `
                $next, $probe.Reason, $rb, (Get-AbortCooldown), $entry.kind, $entry.step, $waitMin)
              $recycleReason = "切桶失败已回滚到 $rb，换个出口重连"
            }
          }
        }
        }   # ← 结束"归因预检通过（确实有可能是隧道桶的锅）才走上面这段轮换"
      }

      if ($recycleReason) { Invoke-ShimRecycle $recycleReason | Out-Null }
    }

    # 台账驱动的两件事：① 消费 shim 的隧道失效信号（可能当场自愈或记 route）；
    # ② 处理到期复探。刚切换/刚探针过的 60 秒内都不做——那时台账和 shim 日志还在落定，
    # 连着探测会把一次正常换桶拖成一串无谓请求（并且多烧出口连接）。
    if (((Get-Date) - $lastSwitchAt).TotalSeconds -ge 60 -and ((Get-Date) - $lastAbortAt).TotalSeconds -ge 60) {
      Update-FromTunnelFail
      Invoke-DueRecheck
    }

    if ($Once) { break }
    Start-Sleep -Seconds $Interval
  }
} finally {
  if ($hasHandle) {
    try { $mutex.ReleaseMutex() } catch { }
  }
  $mutex.Dispose()
  Write-Log '[STOP] 额度守护退出'
}
exit 0
