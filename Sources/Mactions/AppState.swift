import AppKit
import IOKit.pwr_mgt
import MactionsCore
import SwiftUI

/// One row in the live runner list: which OS + repo a runner belongs to + state.
/// `Equatable` so `sync()` can skip republishing an unchanged fleet — every
/// assignment to a `@Published` fires `objectWillChange`, which invalidates the
/// whole dashboard (one NSHostingView), so a no-op write costs a full relayout.
struct FleetRunnerRow: Identifiable, Equatable {
  let os: RunnerOS
  let repoFullName: String
  let runner: ManagedRunner
  var id: String { "\(repoFullName)#\(runner.id)" }
}

extension Notification.Name {
  /// Posted by `AppState.sync()` whenever the *structural* fleet set — the
  /// runner rows or watched repos that back the dashboard's two virtualized
  /// `List`s — actually changes. `DashboardWindowController` observes this to
  /// force a one-shot relayout, so a `List`/`NSTableView` that dropped into a
  /// blank-frame state under churn repaints without the user nudging the window.
  static let mactionsFleetStructureChanged = Notification.Name(
    "com.kyter.mactions.fleetStructureChanged")
}

/// The app's single source of truth. Owns auth + config, drives one
/// `RunnerOrchestrator` per selected repo, and republishes to SwiftUI. A
/// singleton so the `AppDelegate` can reach it during termination.
@MainActor
final class AppState: ObservableObject {
  static let shared = AppState()
  let lifecycle = FleetLifecycle()
  private var isQuitting = false

  // Config. The whole per-(repo,platform) plan is ONE published value, persisted
  // as JSON under `fleetPlanV2`; `selectedRepos` is derived from it. This replaces
  // the old flat globals (selectedRepos/selectedOSes/labelsText/runnersPerRepo),
  // which only ever applied one uniform combo to every repo.
  @Published var plan = FleetPlan()
  /// The configured repos (derived from the plan) — for call sites that just need
  /// the repo list (orphan reaping, busy polling, the add-repo picker's checkmarks).
  var selectedRepos: [RepoRef] { plan.repos.map(\.repo) }
  /// OAuth App client id for device-flow sign-in. Optional.
  @Published var clientId = ""

  // Windows runner (OPT-IN — nothing heavy happens until the user clicks the
  // "Set up Windows runner" button). All persisted to UserDefaults.
  /// Set once the one-time base-image build has succeeded. Gates the Windows OS
  /// tile: Windows isn't selectable until an image exists.
  @Published var windowsImageReady = false
  /// Name of the base VM `prepare-windows-image` built (what we clone per job).
  @Published var windowsBaseImage = "win11-runner-base"
  /// True while the (long, multi-GB) image-prep flow is running. Disables the
  /// button so it can't be double-fired.
  @Published var windowsSetupBusy = false
  /// The current phase of the running base-image build, driven by streaming the
  /// prep scripts' output (`WindowsSetupProgress`). `nil` when no build is
  /// running. Powers the live stepper in the popover.
  @Published var windowsSetupStep: WindowsSetupStep?
  /// A short sub-status under the active step (install ticks, milestones, resume
  /// notice). `nil` clears it.
  @Published var windowsSetupDetail: String?
  /// After a FAILED base build: a user-facing explanation that persists until the
  /// next build, so the Windows pane shows what went wrong instead of silently
  /// reverting to the maintenance nudge. `nil` when the last build succeeded / none
  /// ran / one is in progress. `windowsSetupFailureIsExternal` flags an upstream/
  /// network cause (UUP dump down, a 522) — "not your setup, safe to retry" — vs a
  /// local one, so the UI can frame + tint it accordingly.
  @Published var windowsSetupFailure: String?
  @Published var windowsSetupFailureIsExternal = false
  /// Build options (persisted): show the build VM's window in Fusion
  /// (`MACTIONS_BUILD_GUI`) and keep a failed build's disk for offline forensics
  /// (`MACTIONS_KEEP_FAILED`). The env knobs exist for CLI runs; these surface
  /// them in the GUI app, which can't set env vars any other way.
  @Published var windowsBuildShowsWindow = false
  @Published var windowsKeepFailedDisk = false
  /// Durable transcript of the LAST base build, success or failure (the
  /// `prepare-windows-image-<stamp>.log` written after every attempt) — drives
  /// the "View build log" buttons. Restored on launch from the newest log on
  /// disk so it survives an app restart.
  @Published var windowsBuildLogPath: String?
  /// One-line "what's in my base" summary (Windows build · recipe · built date ·
  /// Tools · duration), composed from the recorded build/recipe/health files.
  /// `nil` when no base has been built. Refreshed when the pane appears + after
  /// a successful build.
  @Published var windowsBaseSummary: String?
  /// The guest's own `C:\setup\logs\bootstrap.log`, copied out by
  /// `fusion-windows-base` in the sentinel→power-off window. `nil` if the last
  /// build predates the capture or the copy didn't land.
  @Published var windowsGuestLogPath: String?
  /// Set by `cancelWindowsSetup()` so the result handler frames the (expected)
  /// "powered off without sentinel" script failure as a user cancel, not an error.
  private var windowsSetupCancelled = false
  /// Latest prerequisite scan (Homebrew, hypervisor, converter tools). Drives the
  /// preflight checklist; refreshed when the Windows section appears + after an
  /// install. `nil` until the first scan.
  @Published var windowsPreflight: WindowsPreflight.Report?
  /// True while the free-deps installer (`brew install …`) is running. Disables
  /// the "Install free prerequisites" button so it can't be double-fired.
  @Published var windowsPreflightBusy = false
  /// A "newer Windows build available — rebuild" nudge, surfaced in the Windows
  /// section as its OWN line. Deliberately NOT folded into `statusMessage`: the
  /// check fires on every popover `onAppear`, and writing the status line there
  /// clobbered the live "Online: N runners…" line just because the menu reopened.
  @Published var windowsUpdateNotice: String?
  /// The structured reason the base image needs a rebuild (or `.upToDate`). Drives
  /// the reason-aware banner + "rebuild needed" badge in the UI; distinct from
  /// `windowsUpdateNotice` (the rendered string) so the View can branch on the
  /// KIND of staleness — a newer OS build vs an updated provisioning recipe.
  @Published var windowsMaintenance: WindowsImage.MaintenanceReason = .upToDate
  /// Throttle the update check's network request so reopening the popover doesn't
  /// hit UUP dump every time. `nil` until the first check.
  private var lastWindowsUpdateCheck: Date?
  /// The last latest-GA build the network check learned, cached so a recipe-only
  /// recompute on a later `onAppear` can still weigh the OS dimension without
  /// re-hitting the network (the recipe check itself is local + unthrottled).
  private var lastKnownLatestBuild: String?

  // Linux runner (OPT-IN — like Windows, nothing heavy happens until the user
  // taps the Linux tile to set it up). Each ephemeral runner is a throwaway
  // container; "setup" is just pulling the official runner image (seconds), not a
  // 30–40 min base build. All persisted to UserDefaults.
  /// Set once the runner image is pulled AND a container daemon is up. Gates the
  /// Linux OS tile: Linux isn't selectable until the image is ready.
  @Published var linuxImageReady = false
  /// The runner container image (official `ghcr.io/actions/actions-runner`,
  /// multi-arch; the native arm64 variant runs on Apple Silicon). Persisted;
  /// defaults to the `:latest` tag.
  @Published var linuxRunnerImage = LinuxRunnerImage.imageRef()
  /// True while the image pull is running. Disables the tile so it can't double-fire.
  @Published var linuxSetupBusy = false
  /// The current phase of Linux setup (verify daemon → pull image), driven by
  /// streaming the pull output (`LinuxSetupProgress`). `nil` when none is running.
  @Published var linuxSetupStep: LinuxSetupStep?
  @Published var linuxSetupDetail: String?
  /// After a FAILED setup: a user-facing explanation that persists until the next
  /// attempt. `linuxSetupFailureIsExternal` flags a transient registry/network
  /// blip ("not your setup — retry") vs a local cause (no daemon / no runtime).
  @Published var linuxSetupFailure: String?
  @Published var linuxSetupFailureIsExternal = false
  /// Durable transcript of the last image pull (drives a "View pull log" button).
  @Published var linuxBuildLogPath: String?
  /// Live diagnosis of the Linux substrate. This is deliberately separate from
  /// the persisted `linuxImageReady` flag because that flag can go stale when the
  /// Apple container daemon is stopped or the local image is pruned outside the
  /// app.
  @Published var linuxAvailability: LinuxAvailability = .unknown
  /// The local runner image (when it was published), read with the availability.
  @Published private(set) var linuxImageDetails: LinuxImageDetails?
  /// Mirrors of `linuxImageRefresher` for Settings: a check for a newer runner
  /// image is running, and how the last one ended.
  @Published private(set) var linuxImageChecking = false
  @Published private(set) var linuxImageLastCheck: LinuxImageRefresher.LastCheck?

  enum LinuxAvailability: Equatable {
    case unknown
    case ready
    case notSetUp
    case runtimeMissing
    case daemonUnavailable
    case imageMissing

    var needsAction: Bool {
      switch self {
      case .notSetUp, .runtimeMissing, .daemonUnavailable, .imageMissing: return true
      case .unknown, .ready: return false
      }
    }
  }

  // Repo discovery (for the searchable picker).
  @Published var availableRepos: [RepoRef] = []
  @Published var reposLoading = false

  // Auth.
  @Published var isSignedIn = false
  @Published var authBusy = false
  @Published var pendingDeviceCode: GitHubAuth.DeviceCode?

  // Fleet runtime.
  @Published var state: FleetState = .offline {
    didSet {
      updateSleepAssertion()
      updateStorageSampling()
    }
  }

  /// Held while the fleet is anything but `.offline` so the Mac cannot IDLE-sleep
  /// out from under a running job. Found live (2026-06-09, release v0.0.21): the
  /// display idled off mid-release, macOS initiated sleep, `systemWillSleep` took
  /// the fleet offline by design — killing two busy build legs (the macOS job
  /// surfaced as "The operation was canceled", the Windows VM as "runner lost
  /// communication") — and `systemDidWake` re-provisioned 20s later. With this
  /// assertion, idle never triggers sleep while runners exist; the willSleep
  /// handler now only fires for lid-close / user-initiated sleep, where taking
  /// jobs down really is the right call (the machine is going away). The
  /// assertion is `PreventUserIdleSystemSleep`: it does NOT keep the display on
  /// and does NOT block forced sleep.
  private var sleepAssertionID: IOPMAssertionID = 0

  private func updateSleepAssertion() {
    let shouldHold = state != .offline
    let holding = sleepAssertionID != 0
    if shouldHold, !holding {
      var id: IOPMAssertionID = 0
      let result = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Mactions: self-hosted runners online" as CFString,
        &id)
      if result == kIOReturnSuccess { sleepAssertionID = id }
    } else if !shouldHold, holding {
      IOPMAssertionRelease(sleepAssertionID)
      sleepAssertionID = 0
    }
  }
  @Published var runners: [FleetRunnerRow] = []
  /// Scale-from-zero observability: matching QUEUED jobs per watched repo
  /// (summed across that repo's combos, from each orchestrator's last
  /// successful queue poll). What lets the UI tell "watching, nothing queued"
  /// apart from "spinning up for N jobs" while the runner list is empty.
  /// (A job whose labels satisfy MORE than one of a repo's combos is counted
  /// once per combo — that mirrors the fleet's provisioning intent: each
  /// matching combo provisions for it and the loser is trimmed.)
  @Published var repoQueuedJobs: [String: Int] = [:]
  /// Repos with a live orchestrator (explicit + all-repos discovered) — what
  /// "armed and watching" actually means per repo. A configured repo whose
  /// combos were all skipped (image not built, budget 0) is NOT in this set.
  @Published var watchedRepos: Set<String> = []
  var watchedRepoCount: Int { watchedRepos.count }
  /// Repos whose most recent queue poll FAILED (any combo): "watching" would
  /// be a lie — the queue state is unknown until a poll succeeds.
  @Published var repoPollFailing: Set<String> = []
  /// Repos with queued demand that a budget-denied provision is waiting on.
  @Published var repoWaitingForCapacity: Set<String> = []
  /// Repos whose runners are repeatedly dying during launch (dead daemon, bad
  /// base image): repo → the orchestrator's last launch error.
  @Published var repoLaunchFailure: [String: String] = [:]
  /// OSes whose launches the host-wide `LaunchGate` paused because their
  /// runners kept failing to reach GitHub: the dashboard's "paused" bars.
  @Published var launchPauses: [LaunchGate.Pause] = []
  /// Repos with queued demand that a paused OS is holding: repo → that OS.
  @Published var repoLaunchPaused: [String: RunnerOS] = [:]
  /// Names of OUR runners GitHub reports as `busy` (executing a job right now).
  /// Polled by the Runners pane so the activity ring spins only during a real job,
  /// not for an idle-but-online runner. Empty when offline.
  @Published var busyRunnerNames: Set<String> = []

  /// Map a GitHub Actions API failure to a user-facing reason. A 403/404 on the
  /// runs/jobs endpoints almost always means the signed-in token can register
  /// runners (Administration scope) but can't READ Actions — the single most
  /// common cause of "steps/logs never show". Surfaced instead of being swallowed
  /// as a silent "no job".
  static func actionsErrorMessage(_ error: Error) -> String {
    if case GitHubClient.ClientError.http(let code, _) = error, code == 403 || code == 404 {
      return
        "GitHub returned \(code) reading this repo's Actions. The signed-in token can register runners but may lack \"Actions: read\" — reconnect with a classic token that has the `repo` scope, or a fine-grained token with Actions: Read-only."
    }
    return "Couldn't reach GitHub Actions: \(error.localizedDescription)"
  }
  @Published var statusMessage: String?
  /// Finished runs (newest first), surfaced in the dashboard window's history.
  /// Loaded from disk on launch and appended to as runners exit; persisted off
  /// the main actor. "Past runs since turning on" — and across restarts.
  @Published var runHistory: [RunRecord] = []

  // In-app Settings presentation. The primary window is an AppKit-hosted
  // NSWindow, so the SwiftUI `Settings` scene's `showSettingsWindow:` action
  // never reaches a responder from here — the old toolbar gear was a dead button.
  // Instead we present `SettingsRootView` in our own NON-MODAL companion window
  // (SettingsWindowController), so settings live IN the app (the user's ask) yet
  // don't overlay the live runner list or trap a running base build the way a
  // modal sheet did.
  /// Which Settings tab to open on present — lets a "needs setup" tap on a
  /// platform tile jump straight to the Windows / Linux tab.
  @Published var settingsTab: SettingsTab = .general

  /// Open the Settings window, optionally on a specific tab.
  func presentSettings(_ tab: SettingsTab = .general) {
    settingsTab = tab
    SettingsWindowController.shared.show()
  }

  /// A persistent, dismissible error for BLOCKING failures (sign-in failed,
  /// go-online refused). `statusMessage` is transient — the next action
  /// overwrites it and it's invisible behind windows — so a failure the user must
  /// act on would otherwise vanish unseen. This stays until dismissed or the next
  /// attempt clears it. Shown as a banner at the top of the dashboard.
  @Published var errorBanner: String?

  /// Surface a blocking failure both as the persistent banner and the status line.
  private func reportBlockingError(_ message: String) {
    errorBanner = message
    statusMessage = message
  }

  /// One orchestrator per combo, keyed `<owner/name>#<RunnerOS.rawValue>`.
  private var orchestrators: [String: RunnerOrchestrator] = [:]
  /// The OS each orchestrator key belongs to, so the live runner list can show
  /// the right logo. Same keys as `orchestrators`; cleared together.
  private var fleetOS: [String: RunnerOS] = [:]
  /// The bare `owner/name` each orchestrator key belongs to, so `sync()` maps a
  /// runner back to its repo without parsing the key. Same keys; cleared together.
  private var fleetRepo: [String: String] = [:]
  /// Bumped on every goOnline/goOffline so a slow goOnline Task (e.g. blocked
  /// on the agent download) can detect that the user went offline meanwhile and
  /// abort instead of reviving a dead fleet.
  private var fleetEpoch = 0
  /// Retained while online so ALL-REPOS discovery can create orchestrators on
  /// demand (the factories are otherwise locals of `goOnline`). Cleared with
  /// the fleet.
  private var fleetFactories: [RunnerOS: RunnerProviderFactory] = [:]
  /// The live shared capacity ledger every orchestrator (explicit + discovered)
  /// draws on. One per online generation; cleared with the fleet.
  private var fleetBudget: HostBudget?
  /// The host-wide launch circuit breaker every orchestrator (explicit +
  /// discovered) asks before launching. One per online generation, so a fresh
  /// go-online starts with a clean slate; cleared with the fleet.
  private var launchGate: LaunchGate?
  /// The idle container that keeps the Linux network's bridge up while Linux
  /// runners are armed, so a Windows VM can't be given the same bridge and
  /// delete it under a running Linux job when it powers off (see
  /// `LinuxNetworkAnchor`). One per online generation; stopped with the fleet.
  private var networkAnchor: LinuxNetworkAnchor?
  /// Checks for a newer Linux runner image at go-online and about once a day while
  /// Linux runners are armed. One for the app's lifetime, so a download that is still
  /// running when the fleet stops is joined, not repeated, by the next go-online.
  private let linuxImageRefresher = LinuxImageRefresher()
  /// Orchestrator keys created by all-repos DISCOVERY (seeded from the plan's
  /// defaults) rather than the explicit plan — reaped when their repo's queue
  /// goes quiet. Same key space as `orchestrators`.
  private var discoveredKeys: Set<String> = []
  /// Consecutive quiet discovery scans per discovered key (reaped at 2 — one
  /// quiet scan can be a race with a job that's mid-pickup).
  private var discoveryQuietScans: [String: Int] = [:]
  private var discoveryTask: Task<Void, Never>?
  /// The all-repos loop's wait between scans; a network change cuts it short
  /// (`networkPathChanged`) so a scan that failed while the network was down
  /// isn't followed by a full minute of nothing once it is back.
  private let discoveryWait = KickableWait()
  /// One shared control plane per repo (explicit AND discovered), kept for the
  /// online session: same-repo combos + the discovery probe collapse into one
  /// queued-jobs fetch per tick window, and the underlying client's ETag store
  /// makes unchanged re-polls free against the rate limit.
  private var fleetControlPlanes: [String: SharedRepoControlPlane] = [:]
  /// Discovered repos whose crash-ghost sweep already ran this session (the
  /// analog of goOnline's per-explicit-repo sweep; once per repo, and only
  /// before its first orchestrator exists — a later sweep would deregister
  /// live sibling runners).
  private var sweptDiscoveredRepos: Set<String> = []
  private var discoveryRepoListRefreshedAt = Date.distantPast
  private let defaults = UserDefaults.standard

  init() {
    clientId = defaults.string(forKey: "clientId") ?? ""
    windowsImageReady = defaults.bool(forKey: "windowsImageReady")
    windowsBaseImage = defaults.string(forKey: "windowsBaseImage") ?? windowsBaseImage
    windowsBuildShowsWindow = defaults.bool(forKey: "windowsBuildShowsWindow")
    windowsKeepFailedDisk = defaults.bool(forKey: "windowsKeepFailedDisk")
    linuxImageReady = defaults.bool(forKey: "linuxImageReady")
    linuxRunnerImage = defaults.string(forKey: "linuxRunnerImage") ?? linuxRunnerImage
    linuxAvailability = linuxImageReady ? .unknown : .notSetUp
    linuxBuildLogPath = Self.latestLinuxPullLogPath()
    linuxImageRefresher.onChange = { [weak self] in self?.linuxImageCheckChanged() }
    // Re-point "View build log" at the newest transcript on disk (cheap dir
    // listing) and recompose the base summary — both survive restarts.
    windowsBuildLogPath = Self.latestBuildLogPath()
    refreshWindowsBaseInfo()
    // Load the per-(repo,platform) plan. New key `fleetPlanV2` (JSON); if absent
    // (upgrade from the flat model), migrate the four legacy flat keys into one
    // FleetPlan that reproduces today's exact go-online fleet, then persist it
    // once. The legacy keys are LEFT in place for one release (downgrade-safe).
    if let data = defaults.data(forKey: "fleetPlanV2"),
      let decoded = try? JSONDecoder().decode(FleetPlan.self, from: data)
    {
      plan = decoded
    } else {
      let oses = RunnerOS.restoreSelection(
        savedRawValues: defaults.stringArray(forKey: "selectedOSes"),
        legacyWindowsEnabled: defaults.bool(forKey: "windowsEnabled"),
        windowsImageReady: windowsImageReady)
      plan = FleetPlan.migrate(
        repoFullNames: defaults.stringArray(forKey: "selectedRepos") ?? [],
        oses: oses,
        labels: Self.parseLabels(defaults.string(forKey: "labels") ?? ""),
        runnersPerRepo: max(1, defaults.integer(forKey: "runnersPerRepo")),
        windowsImageReady: windowsImageReady,
        linuxImageReady: linuxImageReady)
      defaults.set(try? JSONEncoder().encode(plan), forKey: "fleetPlanV2")
    }
    let planBeforeLabelNormalization = plan
    plan.normalizeWorkflowLabels()
    if plan != planBeforeLabelNormalization {
      defaults.set(try? JSONEncoder().encode(plan), forKey: "fleetPlanV2")
    }
    isSignedIn = TokenStore.load() != nil
    // Restore past-run history (small JSON; cheap synchronous read like the
    // token/config loads above) so the dashboard has it immediately on open.
    runHistory = RunHistoryStore.load()
    // Warm the per-VM footprint cache off the main actor (avoids a main-thread
    // VMX read during dashboard renders).
    refreshWindowsPerVMGB()
    // Reap anything a previous crash / force-quit left behind (orphaned runner
    // processes, leaked Windows VM clones) BEFORE the user does anything — not
    // just on go-online. Off the main actor so app launch isn't blocked on the
    // shell-outs. This is the backstop for clones the 6s quit budget couldn't
    // tear down in time.
    Task.detached { HostCleanup.sweepOrphans() }
  }

  func saveConfig() {
    defaults.set(try? JSONEncoder().encode(plan), forKey: "fleetPlanV2")
    defaults.set(clientId, forKey: "clientId")
    defaults.set(windowsImageReady, forKey: "windowsImageReady")
    defaults.set(windowsBaseImage, forKey: "windowsBaseImage")
    defaults.set(windowsBuildShowsWindow, forKey: "windowsBuildShowsWindow")
    defaults.set(windowsKeepFailedDisk, forKey: "windowsKeepFailedDisk")
    defaults.set(linuxImageReady, forKey: "linuxImageReady")
    defaults.set(linuxRunnerImage, forKey: "linuxRunnerImage")
  }

  /// Parse a comma-separated label string into a trimmed, non-empty token list.
  static func parseLabels(_ text: String) -> [String] {
    text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter {
      !$0.isEmpty
    }
  }

  // MARK: Plan mutation (the per-(repo,platform) config)
  //
  // Per-combo edits (enable/count) are allowed WHILE ONLINE: the live
  // orchestrators snapshot the plan at go-online and don't re-read it, so editing
  // can't race them — it just won't take effect until the fleet restarts. We mark
  // `pendingRestart` so the UI offers a one-click "restart fleet to apply" instead
  // of forcing a full manual offline→edit→online cycle for a count tweak.
  // Repo ADD/REMOVE stays offline-only: the live grid is keyed off
  // `plan.repos`, so removing a repo online would hide a still-running runner.

  /// Set true when a per-combo edit lands while the fleet is live (not offline),
  /// so the change is staged but not yet applied. Cleared on go-online/go-offline.
  @Published var pendingRestart = false

  /// Content for the dashboard "a runner base needs a rebuild" banner — the
  /// prominent, always-visible analog of `pendingRestart`, so a stale base is
  /// noticeable on the dashboard instead of buried in the Settings pane. The
  /// fleet keeps running on the existing base (non-blocking), so this is a nudge,
  /// not a gate; the action deep-links to the pane that rebuilds it.
  struct ActionNotice: Equatable {
    let text: String
    /// SF Symbol (data, not a view) matching the reason — keeps the dashboard
    /// bar and the Settings banner visually consistent.
    let icon: String
    /// Where "Rebuild…" jumps so the user lands on the actual rebuild controls.
    let tab: SettingsTab
    /// Button text for the dashboard bar.
    let actionTitle: String
  }

  /// The active rebuild nudge, or `nil` when every runner base is current.
  ///
  /// Only Windows has a rebuild lifecycle today: its base image is the one
  /// cached/auto-refreshed artifact, so it can drift (a newer Win11 build, or an
  /// updated provisioning recipe). macOS runs the agent on the bare host and
  /// refreshes the cached template automatically on go-online, and Linux pulls
  /// the official runner image (no recipe to drift) — neither surfaces a rebuild
  /// nudge. New rebuildable bases plug their own branch in here and the dashboard
  /// banner renders them with no further wiring.
  var rebuildNotice: ActionNotice? {
    if windowsMaintenance.needsRebuild, let notice = windowsUpdateNotice {
      let icon: String
      switch windowsMaintenance {
      case .osBuildAvailable: icon = "arrow.up.circle"
      case .provisioningOutdated: icon = "wrench.and.screwdriver"
      case .both: icon = "exclamationmark.triangle"
      case .upToDate, .notBuilt: icon = "arrow.clockwise.circle"
      }
      return ActionNotice(text: notice, icon: icon, tab: .windows, actionTitle: "Rebuild…")
    }
    return nil
  }

  /// A Linux setup/repair nudge for the dashboard. Unlike Windows rebuilds, this
  /// is not a version-update lifecycle; it is a live availability problem (no
  /// runtime, daemon down, image missing). Only show it when Linux is actually in
  /// the requested plan/defaults.
  var setupNotice: ActionNotice? {
    guard linuxRequestedByPlan, linuxAvailability.needsAction,
      let notice = linuxAvailabilityNotice
    else { return nil }
    return ActionNotice(
      text: notice, icon: linuxAvailabilityIcon, tab: .linux,
      actionTitle: "Open Linux Settings")
  }

  func isSelected(_ repo: RepoRef) -> Bool { plan.repos.contains { $0.repo == repo } }

  /// Add (with default platforms) or remove a repo. Used by the add-repo picker.
  /// Offline-only: the live grid is keyed off `plan.repos`, so changing membership
  /// online would desync the displayed fleet from the running one.
  func toggleRepo(_ repo: RepoRef) {
    guard state == .offline else { return }
    if isSelected(repo) { plan.removeRepo(id: repo.fullName) } else { plan.addRepo(repo) }
    saveConfig()
  }

  func addRepo(_ repo: RepoRef) {
    guard state == .offline else { return }
    plan.addRepo(repo)
    saveConfig()
  }

  func removeRepo(id: String) {
    guard state == .offline else { return }
    plan.removeRepo(id: id)
    saveConfig()
  }

  /// Note a per-combo edit: persist, and if the fleet is live flag a pending
  /// restart so the change is applied on the next go-online. Gated to the STABLE
  /// `.online` state (not just `!= .offline`): edits are UI-disabled during the
  /// transient `.starting`/`.stopping` restart window (see `isTransitioning`), so
  /// an edit can't land after goOnline snapshots the plan yet before it clears the
  /// flag — which would silently strand the edit (unapplied but not flagged).
  /// Invariant: `pendingRestart == true` ⟹ `state == .online`.
  private func noteComboEdit() {
    saveConfig()
    if state == .online { pendingRestart = true }
  }

  /// True during the brief go-online / go-offline transition. Config edit controls
  /// disable on it (like the Go-online button) so nothing races the snapshot.
  var isTransitioning: Bool { state == .starting || state == .stopping }

  /// Enable/disable a `(repo, platform)` combo (the inspector's platform toggle).
  func setPlatform(_ os: RunnerOS, enabled: Bool, repoID: String) {
    plan.setPlatform(os, enabled: enabled, in: repoID)
    noteComboEdit()
  }

  /// Set a combo's runner count (any platform; go-online's RAM/CPU budget still
  /// caps the live Windows/Linux total).
  func setCount(_ count: Int, os: RunnerOS, repoID: String) {
    plan.setCount(count, os: os, in: repoID)
    noteComboEdit()
  }

  /// Set a repository's Linux extras (Docker, Rosetta); applied on the next go-online,
  /// like every other per-combo edit.
  func setLinuxOptions(_ options: LinuxRunnerOptions, repoID: String) {
    plan.setLinuxOptions(options, in: repoID)
    noteComboEdit()
  }

  /// Whether this Mac can give Linux runners Rosetta (a repository's `rosetta` extra
  /// is dropped, label and all, when it can't).
  var rosettaInstalled: Bool { LinuxRunnerOptions.rosettaInstalled() }

  /// Toggle the ALL-REPOS scope: when on, the online fleet also watches every
  /// admin repo (discovery seeded from the default platforms) — not just the
  /// explicit list. Staged like every other plan edit.
  func setAllRepos(_ enabled: Bool) {
    plan.allRepos = enabled
    noteComboEdit()
  }

  /// Apply staged per-combo edits to the live fleet: take it offline, then back
  /// online (which re-reads the plan). The one-click form of the manual cycle.
  func restartFleet() {
    guard state == .online, !isQuitting else { return }
    lifecycle.restart { [self] in
      await tearDownFleet(interruption: .restart)
    } resume: { [self] in
      goOnline()
    }
  }

  // MARK: New-repo defaults (Settings → General)

  func setDefaultMacOSCount(_ count: Int) {
    plan.setDefaultCount(count, for: .macOS)
    noteDefaultsEdit()
  }

  func defaultCount(for os: RunnerOS) -> Int {
    plan.defaultCount(for: os)
  }

  func setDefaultCount(_ count: Int, os: RunnerOS) {
    plan.setDefaultCount(count, for: os)
    noteDefaultsEdit()
  }

  /// Whether a platform is auto-enabled on a freshly-added repo.
  func isDefaultPlatform(_ os: RunnerOS) -> Bool { plan.defaultPlatforms.contains(os.rawValue) }

  /// Defaults edits normally affect only future repo adds (plain save). Under
  /// ALL-REPOS mode they are live discovery inputs (the platform match set and
  /// seed counts) while the armed factories stay frozen from goOnline —
  /// so stage a restart like any other combo edit instead of half-applying.
  private func noteDefaultsEdit() {
    if plan.isAllRepos { noteComboEdit() } else { saveConfig() }
  }

  func setDefaultPlatform(_ os: RunnerOS, on: Bool) {
    var set = Set(plan.defaultPlatforms)
    if on { set.insert(os.rawValue) } else { set.remove(os.rawValue) }
    plan.defaultPlatforms = RunnerOS.allCases.map(\.rawValue).filter { set.contains($0) }
    noteDefaultsEdit()
  }

  // MARK: Auth

  var gitHubCLIAvailable: Bool { GitHubCLIAuth.isAvailable() }

  func signInWithGitHubCLI() {
    do {
      let token = try GitHubCLIAuth.currentToken()
      try TokenStore.save(token)
      resetActionsCaches()
      isSignedIn = true
      errorBanner = nil
      statusMessage = "Signed in via GitHub CLI."
      Task { await loadRepos() }
    } catch {
      reportBlockingError("Couldn't use the GitHub CLI login: \(error.localizedDescription)")
    }
  }

  func signInWithDeviceFlow() {
    guard !clientId.isEmpty else {
      reportBlockingError("Add an OAuth client id in Settings, or paste a token below.")
      return
    }
    authBusy = true
    statusMessage = nil
    errorBanner = nil
    Task {
      do {
        let code = try await GitHubAuth.requestDeviceCode(clientId: clientId)
        pendingDeviceCode = code
        NSWorkspace.shared.open(code.verificationURI)
        let token = try await GitHubAuth.pollForToken(clientId: clientId, deviceCode: code)
        try TokenStore.save(token)
        resetActionsCaches()
        isSignedIn = true
        errorBanner = nil
        statusMessage = "Signed in."
        await loadRepos()
      } catch {
        reportBlockingError("Sign-in failed: \(error.localizedDescription)")
      }
      pendingDeviceCode = nil
      authBusy = false
    }
  }

  func signInWithToken(_ token: String) {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    do {
      try TokenStore.save(trimmed)
      resetActionsCaches()
      isSignedIn = true
      errorBanner = nil
      statusMessage = "Token saved."
      Task { await loadRepos() }
    } catch {
      reportBlockingError("Couldn't store the token: \(error.localizedDescription)")
    }
  }

  func signOut() {
    goOffline()
    try? TokenStore.clear()
    resetActionsCaches()
    isSignedIn = false
    availableRepos = []
    statusMessage = "Signed out."
  }

  // MARK: Repo discovery

  func loadReposIfNeeded() async {
    guard isSignedIn, availableRepos.isEmpty, !reposLoading else { return }
    await loadRepos()
  }

  func loadRepos() async {
    guard let token = TokenStore.load() else { return }
    guard !reposLoading else { return }  // dedupe concurrent loads
    reposLoading = true
    defer { reposLoading = false }
    do {
      let repos = try await GitHubRepoLister(token: token).listAdminRepos()
      availableRepos = repos
      // Drop any configured repo the account can no longer admin.
      let admin = Set(repos)
      let before = plan.repos.count
      plan.repos.removeAll { !admin.contains($0.repo) }
      if plan.repos.count != before { saveConfig() }
      if repos.isEmpty {
        statusMessage = "No repos you can administer were found for this account."
      }
    } catch is CancellationError {
      // The popover closed mid-load; not worth surfacing.
    } catch let error as URLError where error.code == .cancelled {
      // Request cancelled (popover dismissed / superseded). Ignore.
    } catch {
      statusMessage = "Couldn't load repos: \(error.localizedDescription)"
    }
  }

  // MARK: Fleet

  func toggleOnline() {
    state == .offline ? goOnline() : goOffline()
  }

  func goOnline() {
    guard state == .offline, !isQuitting, lifecycle.allowsStart else { return }
    errorBanner = nil  // a fresh attempt clears any prior blocking error
    guard let token = TokenStore.load() else {
      reportBlockingError("Sign in to GitHub first.")
      return
    }
    // All-repos mode needs no explicit repo list — discovery finds demand
    // across every admin repo, seeded from the plan's default platforms.
    guard !plan.repos.isEmpty || plan.isAllRepos else {
      reportBlockingError("Add a repository first.")
      return
    }
    let combos = plan.enabledCombos()
    guard !combos.isEmpty || plan.isAllRepos else {
      reportBlockingError(
        "Enable at least one platform for a repo (select it on the left to configure).")
      return
    }
    guard !combos.isEmpty || !plan.defaultPlatforms.isEmpty else {
      reportBlockingError("Enable at least one default platform for all repositories.")
      return
    }
    // Persisted label sets still need the GitHub routing floor: a combo whose
    // labels are empty or drop `self-hosted` would register a runner no workflow
    // can target. Hard-block here rather than let the job hang unmatched.
    let invalid = plan.invalidCombos()
    guard invalid.isEmpty else {
      let names = invalid.map { "\($0.repo.name) (\($0.os.displayName))" }.joined(separator: ", ")
      reportBlockingError(
        "Fix labels for: \(names). Each combo's labels must be non-empty and include `self-hosted`."
      )
      return
    }
    // The Windows base image is mid-(re)build — going online would clone a base
    // that's being wiped/rebuilt. Make the UI disable a hard guard too.
    guard !windowsSetupBusy else {
      reportBlockingError("Finish building the Windows base image before going online.")
      return
    }
    saveConfig()
    fleetEpoch += 1
    let myEpoch = fleetEpoch
    state = .starting
    statusMessage = "Preparing runner agent…"
    let repos = selectedRepos
    // Explicit `[self]`: the whole go-online body reads main-actor state, so the
    // Task captures self strongly — and Swift 6.4's ImplicitStrongCapture
    // diagnostic otherwise flags the ownership MISMATCH with the deliberately
    // weak `[weak self]` orch callbacks below (orch → AppState must not be a
    // retain cycle). Making the outer capture explicit silences the diagnostic
    // while keeping both capture intents as written.
    Task { [self] in
      // Reap a prior crash/force-quit's orphans OFF the main actor — sweepOrphans
      // shells out (pkill + `vmrun stop hard`/`deleteVM` + `rm -rf`), which can
      // block for seconds with leftover clones and would otherwise stall the UI
      // (the launch-time sweep is detached for the same reason). Sequenced BEFORE
      // any provisioning so a stale clone can't survive into this generation.
      await Task.detached { HostCleanup.sweepOrphans() }.value
      guard fleetEpoch == myEpoch else { return }  // went offline during the sweep
      // sweepOrphans clears local disk/clones + kills orphan agent processes,
      // but not the *remote* GitHub registration. A clean go-offline runs
      // stop()'s deregister, but a crash/force-quit skips it, leaving ghost
      // runners that GitHub only auto-prunes much later. Reap them now — before
      // provisioning, so this machine's prefix is provably a prior-session
      // orphan. Also delete offline/non-busy `mactions-*` ghosts from older
      // host-name generations; online or busy runners from another Mac are kept.
      // Per-repo, best-effort.
      for repo in repos {
        guard fleetEpoch == myEpoch else { return }
        await deregisterOrphanRunners(
          GitHubClient(owner: repo.owner, repo: repo.name, token: token),
          includeOfflineMactionsRunners: true)
      }
      guard fleetEpoch == myEpoch else { return }
      var created: [RunnerOrchestrator] = []
      do {
        // An OS is "wanted" when an explicit combo enables it OR all-repos
        // discovery could route a job to it (default platforms).
        let discoveryPlatforms: Set<String> =
          plan.isAllRepos ? Set(plan.defaultPlatforms) : []
        let wantsMac =
          combos.contains { $0.os == .macOS }
          || discoveryPlatforms.contains(RunnerOS.macOS.rawValue)
        let macOSCombos = combos.filter { $0.os == .macOS }
        let windowsCombos = combos.filter { $0.os == .windows }
        let linuxCombos = combos.filter { $0.os == .linux }
        let wantsWindows =
          !windowsCombos.isEmpty || discoveryPlatforms.contains(RunnerOS.windows.rawValue)
        let wantsLinux =
          !linuxCombos.isEmpty || discoveryPlatforms.contains(RunnerOS.linux.rawValue)
        // Concurrent runners the plan could ask for per OS (Σ per-combo caps) —
        // the denominator for the "capped at X" status when the host budget
        // sits below the plan's ceiling.
        let macOSDiscoveryRequested =
          discoveryPlatforms.contains(RunnerOS.macOS.rawValue) ? plan.defaultCount(for: .macOS) : 0
        let windowsDiscoveryRequested =
          discoveryPlatforms.contains(RunnerOS.windows.rawValue)
          ? plan.defaultCount(for: .windows) : 0
        let linuxDiscoveryRequested =
          discoveryPlatforms.contains(RunnerOS.linux.rawValue) ? plan.defaultCount(for: .linux) : 0
        let macOSRequested =
          macOSCombos.reduce(macOSDiscoveryRequested) { $0 + $1.config.count }
        let windowsRequested =
          windowsCombos.reduce(windowsDiscoveryRequested) { $0 + $1.config.count }
        let linuxRequested =
          linuxCombos.reduce(linuxDiscoveryRequested) { $0 + $1.config.count }
        // A fresh free-disk reading for the macOS budget, off the main actor;
        // the storage loop keeps it current from here (`refreshMacOSBudget`).
        await sampleAvailableStorage()
        guard fleetEpoch == myEpoch else { return }
        // Only fetch the macOS agent template when a macOS combo is actually
        // wanted and this Mac's RAM and cores can run one — a Windows/Linux-only
        // plan needs no local agent, and a Mac too small for any macOS job
        // should say so rather than arming runners that can never start. Too
        // little free disk still arms them: they wait for disk space, and the
        // live budget lets them start once it is freed.
        let factory: LocalProcessProviderFactory?
        if wantsMac && macOSBudget.hardwareMaxConcurrentRunners > 0 {
          let template = try await RunnerInstaller.ensureInstalled(token: token)
          guard fleetEpoch == myEpoch else { return }  // went offline during download
          factory = LocalProcessProviderFactory(
            templateDirectory: template, runsRoot: HostCleanup.runsRoot())
        } else {
          factory = nil
        }
        // Windows fleet: only when Windows is wanted AND a base image exists
        // AND VMware Fusion is installed. Never spun up automatically. Fusion is
        // the sole backend (the proven Win11-ARM path).
        let windowsFactory: WindowsVMProviderFactory? =
          (wantsWindows && windowsImageReady)
          ? WindowsVMProviderFactory.detectInstalledCLI().map {
            WindowsVMProviderFactory(baseImage: windowsBaseImage, cli: $0)
          }
          : nil
        // Cap concurrent Windows VMs to what this Mac's RAM can run without
        // thrashing — each clone is a full VM, so N combos each booting one would
        // otherwise swamp the host. 0 => not enough RAM to run any safely (we then
        // skip Windows entirely and say so, rather than lag the Mac). The per-VM
        // footprint is the base VMX's real `memsize` (linked clones inherit it),
        // so a non-default `--ram` base stays in sync with the budget — not a
        // hardcoded 8 GB. Falls back to the default when the VMX can't be read.
        let perVMGB = Self.windowsPerVMGB(baseImage: windowsBaseImage)
        let maxWindowsVMs =
          windowsFactory == nil
          ? 0
          : WindowsVMBudget.maxConcurrentVMs(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory, perVMGB: perVMGB)
        // Linux fleet: only when Linux is wanted, Apple container is installed,
        // AND it's actually ready right now. Re-verify ready() (daemon
        // up + image present) here because the persisted linuxImageReady can be
        // stale (image pruned / daemon stopped) — and a dead-daemon `<cli> run`
        // fails ASYNC (not a throw from start()), so without this gate the
        // orchestrator would churn JIT configs retrying a failing container. The
        // probe shells out, so run it off the main actor.
        let linuxImg = linuxRunnerImage
        let linuxCLI =
          (wantsLinux && linuxImageReady)
          ? LinuxContainerProviderFactory.detectInstalledCLI() : nil
        var linuxReadiness: LinuxContainerReadiness?
        var linuxReady = false
        if let lxCLI = linuxCLI {
          linuxReadiness = await Task.detached { [lxCLI, linuxImg] in
            LinuxContainerProviderFactory.readiness(image: linuxImg, cli: lxCLI)
          }.value
          linuxReady = linuxReadiness?.isReady ?? false
        }
        if wantsLinux {
          if let linuxReadiness {
            applyLinuxAvailability(linuxAvailability(from: linuxReadiness))
          } else if !linuxImageReady {
            applyLinuxAvailability(.notSetUp)
          } else if linuxCLI == nil {
            applyLinuxAvailability(.runtimeMissing)
          }
        }
        guard fleetEpoch == myEpoch else { return }  // went offline during the probe
        let linuxFactory: LinuxContainerProviderFactory? =
          linuxReady
          ? linuxCLI.map { LinuxContainerProviderFactory(image: linuxImg, cli: $0) } : nil
        // Containers are far lighter than a Fusion VM (sub-second start, shared
        // kernel), so the cap is CPU/RAM-driven and looser than the Windows VM
        // budget. 0 => host can't fit even one safely (skip Linux + say so).
        let maxLinux =
          linuxFactory == nil
          ? 0
          : LinuxContainerBudget.effectiveMaxConcurrentContainers(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount)

        // Bring the Linux network's bridge up, and keep it up, BEFORE any
        // orchestrator can boot a Windows VM. A VM that boots while no container
        // runs can be given the bridge number the Linux network reuses; the next
        // Linux runner then shares that bridge, and the VM's power-off deletes it
        // under the running job (two jobs lost on 2026-10-25). Started here,
        // after go-online's orphan sweep, so the sweep can't remove it. A start
        // that fails or times out retries on its own; Linux arms either way.
        if linuxFactory != nil, maxLinux > 0, let lxCLI = linuxCLI {
          let anchor = LinuxNetworkAnchor(cli: lxCLI, image: linuxImg)
          networkAnchor = anchor  // set first, so a go-offline meanwhile stops it
          _ = await Task.detached { anchor.start() }.value
          guard fleetEpoch == myEpoch else { return }  // went offline: teardown stopped it
          // Not awaited: a new image is a few minutes' download, and runners can
          // launch from the one that is here meanwhile.
          if LinuxRunnerImage.updatesItself(linuxImg) {
            linuxImageRefresher.start(.init(cli: lxCLI, image: linuxImg))
          }
        }

        // The live SHARED capacity ledger every combo draws on at provision
        // time. Replaces the old static per-combo grants: scale-from-zero makes
        // demand bursty and concurrent, so capacity is spent when a runner is
        // actually provisioned and refunded when it exits — N combos can no
        // longer pre-claim the whole budget while idle. macOS's limit is read
        // here, not before the awaits above: a disk reading may have landed
        // since, and from now on `refreshMacOSBudget` moves it.
        let budget = HostBudget(limits: [
          .macOS: wantsMac ? macOSBudget.maxConcurrentRunners : 0,
          .windows: maxWindowsVMs, .linux: maxLinux,
        ])
        fleetBudget = budget
        // When an OS's runners keep failing to reach GitHub (on 2026-10-24 a
        // VPN cut the VMs off while the Mac itself stayed online), the gate
        // pauses that OS's launches host-wide instead of letting every combo
        // relaunch into the same broken network each reap cycle.
        let gate = LaunchGate()
        gate.onChange = { [weak self] in self?.scheduleSync() }
        gate.onResume = { [weak self] os in self?.nudgeFleets(os: os) }
        // Linux can be checked without launching a runner: one throwaway
        // container from the runner image tests the VM network and says what
        // is wrong (a VM network the VPN cut off, DNS only, …). It runs off the
        // main actor; the gate starts it only while Linux is paused.
        if linuxFactory != nil, let lxCLI = linuxCLI {
          gate.setProbe(
            { await Task.detached { LinuxNetworkProbe.run(cli: lxCLI, image: linuxImg) }.value },
            for: .linux)
        }
        launchGate = gate
        fleetFactories = [:]
        // macOS arms even at a 0 budget when only free disk is short: that
        // budget follows free disk while online, so its queued jobs wait (the
        // repo reads "waiting for capacity", the status line says why) and
        // start once space is freed.
        if let factory { fleetFactories[.macOS] = factory }
        // A Windows or Linux factory whose budget is 0 must NOT arm discovery:
        // RAM and cores don't change, so it would create orchestrators whose
        // every provision is budget-denied — queued jobs would match, spin up
        // nothing, and wait silently.
        if let windowsFactory, maxWindowsVMs > 0 { fleetFactories[.windows] = windowsFactory }
        if let linuxFactory, maxLinux > 0 { fleetFactories[.linux] = linuxFactory }

        // Stand up one orchestrator per combo, keyed `<owner/name>#<os>` so the
        // live list maps cleanly back to repo + OS (no fragile suffix parsing).
        @MainActor func addOrchestrator(
          repo: RepoRef, os: RunnerOS, factory: RunnerProviderFactory,
          labels: [String], count: Int
        ) async {
          // ONE control plane per repo, shared across its combos: their
          // queued-jobs polls collapse into a single fetch per tick window.
          let plane =
            fleetControlPlanes[repo.fullName]
            ?? SharedRepoControlPlane(
              inner: GitHubClient(owner: repo.owner, repo: repo.name, token: token))
          fleetControlPlanes[repo.fullName] = plane
          let fleet = FleetConfig(
            owner: repo.owner, repo: repo.name, labels: labels, maxRunners: count)
          let orch = RunnerOrchestrator(
            controlPlane: plane, factory: factory, config: fleet, os: os, budget: budget,
            launchGate: gate)
          orch.onChange = { [weak self] in self?.scheduleSync() }
          orch.onRunFinished = { [weak self] record in self?.recordRun(record) }
          let key = "\(repo.fullName)#\(os.rawValue)"
          orchestrators[key] = orch
          fleetOS[key] = os
          fleetRepo[key] = repo.fullName
          created.append(orch)
          await orch.start()
        }

        for combo in combos {
          guard fleetEpoch == myEpoch else { break }
          switch combo.os {
          case .macOS:
            guard wantsMac, let factory else { continue }
            await addOrchestrator(
              repo: combo.repo, os: .macOS, factory: factory,
              labels: combo.config.labels, count: combo.config.count)
          case .windows:
            // The combo keeps its full requested cap; the shared budget bounds
            // LIVE VMs at provision time (0 ⇒ the host can't fit even one — the
            // status line says so and the combo is skipped).
            guard let windowsFactory, maxWindowsVMs > 0 else { continue }
            await addOrchestrator(
              repo: combo.repo, os: .windows, factory: windowsFactory,
              labels: combo.config.labels, count: combo.config.count)
          case .linux:
            guard let linuxFactory, maxLinux > 0 else { continue }
            // The repository's opt-in extras (Docker, Rosetta), as this Mac can
            // provide them, and the `runs-on` labels that advertise them.
            let options = combo.config.linuxOptions.resolved(rosettaInstalled: rosettaInstalled)
            await addOrchestrator(
              repo: combo.repo, os: .linux, factory: linuxFactory.with(options: options),
              labels: combo.config.runnerLabels(for: .linux, rosettaInstalled: rosettaInstalled),
              count: combo.config.count)
          }
        }
        guard fleetEpoch == myEpoch else {
          for orch in created { await orch.stop() }  // user went offline; undo
          return
        }
        state = .online
        errorBanner = nil  // came online cleanly — clear any prior blocking error
        pendingRestart = false  // the live fleet now matches the plan
        sync()
        // Scale-from-zero: ZERO live runners is the NORMAL armed state — runners
        // are provisioned when a matching job is queued and torn down after.
        // Count ARMED repos (orchestrators actually created), not configured
        // ones — a repo whose every combo was skipped isn't being watched, and
        // the header (watchedRepos-based) must not contradict this strip. When
        // they differ, say so: "1 of 2" + the skip reasons appended below.
        let configuredCount = Set(combos.map { $0.repo.fullName }).count
        let armedCount = Set(fleetRepo.values).count
        let scopeText =
          plan.isAllRepos
          ? "all repos"
          : armedCount < configuredCount
            ? "\(armedCount) of \(configuredCount) repos"
            : "\(configuredCount) repo\(configuredCount == 1 ? "" : "s")"
        let lead = "Online — watching \(scopeText) for queued jobs; runners start on demand."
        // If the host budget caps concurrency below what the plan could ask
        // for, say so up front (a silent cap reads as a bug when a burst of
        // jobs only gets some runners). Denominator = Σ per-combo caps. The
        // macOS part goes between `lead` and `tail` (`onlineStatusText`): it
        // follows free disk, so it is rebuilt while online.
        var tail = ""
        if windowsFactory != nil, maxWindowsVMs < windowsRequested {
          let why =
            maxWindowsVMs == 0
            ? "this Mac's RAM can't safely run a \(perVMGB) GB Windows VM"
            : "RAM budget allows \(maxWindowsVMs) at once"
          tail += " Windows capped at \(maxWindowsVMs)/\(windowsRequested) (\(why))."
        }
        if linuxFactory != nil, maxLinux < linuxRequested {
          let why =
            maxLinux == 0
            ? "this Mac can't safely run a Linux container"
            : "capacity allows \(maxLinux) at once"
          tail += " Linux capped at \(maxLinux)/\(linuxRequested) (\(why))."
        }
        // All-repos discovery wants a platform that can't arm (not set up, or
        // budget 0) → say so. Without this, a queued Windows job in a
        // discovered repo would just silently never start — explicit combos
        // get the messages below, discovery-only demand got nothing. (macOS's
        // own part covers it.)
        if plan.isAllRepos {
          if discoveryPlatforms.contains(RunnerOS.windows.rawValue), fleetFactories[.windows] == nil {
            let why =
              windowsFactory == nil
              ? (windowsImageReady
                ? "install VMware Fusion (Settings → Windows)"
                : "build the base image (Settings → Windows)")
              : "this Mac's RAM can't safely run a Windows VM"
            tail += " All-repos Windows discovery off — \(why)."
          }
          if discoveryPlatforms.contains(RunnerOS.linux.rawValue), fleetFactories[.linux] == nil {
            let why =
              linuxFactory == nil
              ? linuxSkipStatusReason
              : "this Mac can't safely run a Linux container"
            tail += " All-repos Linux discovery off — \(why)."
          }
        }
        // A Windows combo was enabled but no base image / Fusion → say so instead
        // of silently skipping it.
        if !windowsCombos.isEmpty, windowsFactory == nil {
          tail +=
            windowsImageReady
            ? " Windows skipped — install VMware Fusion (Settings → Windows)."
            : " Windows skipped — build the base image (Settings → Windows)."
        }
        // A Linux combo was enabled but the runtime/image isn't ready → say which.
        if !linuxCombos.isEmpty, linuxFactory == nil {
          tail += " Linux skipped — \(linuxSkipStatusReason)."
        }
        var status = OnlineStatus(lead: lead, macOSRequested: macOSRequested, tail: tail)
        status.written = onlineStatusText(status)
        onlineStatus = status
        statusMessage = status.written
        startDiscoveryIfNeeded(token: token, epoch: myEpoch)
      } catch {
        guard fleetEpoch == myEpoch else { return }  // went offline: teardown stopped the anchor
        // This path goes straight to `.offline` without `tearDownFleet`, so
        // stop the anchor here: nothing else will, and its container would
        // otherwise outlive the offline fleet (the next go-online's sweep
        // reaps it, but "offline" must mean offline). Same for the image checks.
        linuxImageRefresher.stop()
        if let anchor = networkAnchor {
          networkAnchor = nil
          await Task.detached { anchor.stop() }.value
        }
        reportBlockingError("Failed to start: \(error.localizedDescription)")
        state = .offline
        // Back offline (nothing live) — keep the invariant that a restart bar
        // only shows online. The edits are still in the plan and apply on the
        // next go-online; the error banner explains the failure.
        pendingRestart = false
      }
    }
  }

  /// The go-online status line in parts. The macOS part sits between `lead`
  /// and `tail` and is rebuilt from the live budget whenever it changes,
  /// because free disk moves while online; the rest is fixed for the session.
  private struct OnlineStatus {
    let lead: String
    /// Σ per-combo macOS caps the plan could ask for (0 = macOS not wanted).
    let macOSRequested: Int
    let tail: String
    /// The line as last written. Once anything else replaces it, a budget
    /// change leaves the newer message alone.
    var written = ""
  }
  /// Set when go-online writes the status line; cleared with the fleet.
  private var onlineStatus: OnlineStatus?

  private func onlineStatusText(_ status: OnlineStatus) -> String {
    guard let note = macOSStatusNote(requested: status.macOSRequested) else {
      return status.lead + status.tail
    }
    return "\(status.lead) \(note)\(status.tail)"
  }

  /// Rebuild the go-online status line after a macOS budget change, unless
  /// something newer has replaced it.
  private func refreshOnlineStatusLine() {
    guard state == .online, var status = onlineStatus, statusMessage == status.written else {
      return
    }
    let text = onlineStatusText(status)
    guard text != status.written else { return }
    status.written = text
    onlineStatus = status
    statusMessage = text
  }

  func goOffline() {
    lifecycle.cancelResume()
    // Record the user's intent before scheduling teardown, so a sleep
    // notification in this run-loop turn cannot arm automatic resume.
    if state != .offline { state = .stopping }
    Task { await goOfflineAndWait() }
  }

  func goOfflineAndWait() async {
    await lifecycle.shutDown { [self] in
      await tearDownFleet(interruption: isQuitting ? .quit : .offline)
    }
  }

  func suspendForSleep() {
    lifecycle.willSleep(wasRunning: state == .online || state == .starting) { [self] in
      await tearDownFleet(interruption: .sleep)
    }
  }

  func prepareForQuit() {
    isQuitting = true
    lifecycle.cancelResume()
  }

  /// The dashboard's "Try now" on a paused OS: launch again at once. One more
  /// failure pauses it again (see `LaunchGate.resumeNow`).
  func resumeLaunches(_ os: RunnerOS) {
    launchGate?.resumeNow(os)
  }

  /// The Mac's network path changed (see `NetworkPathWatcher`): Wi-Fi joined
  /// or lost, a VPN connecting or dropping. A paused OS checks again now
  /// instead of at its backoff time, and once the network is usable every
  /// fleet reconciles and the all-repos scan runs now rather than at their
  /// next ticks.
  func networkPathChanged(usable: Bool) {
    guard state == .online || state == .starting else { return }
    launchGate?.networkChanged()
    guard usable else { return }
    nudgeFleets(os: nil)
    if discoveryTask != nil { discoveryWait.kick() }
  }

  /// Run every matching fleet's reconcile now instead of at its next tick:
  /// `os == nil` nudges all of them.
  private func nudgeFleets(os: RunnerOS?) {
    for (key, orch) in orchestrators where os == nil || fleetOS[key] == os {
      orch.nudge()
    }
  }

  /// `interruption` is why the fleet is stopping: a job it cuts off is
  /// recorded in History with that reason.
  private func tearDownFleet(interruption: RunRecord.Interruption) async {
    guard !orchestrators.isEmpty || state != .offline else { return }
    ControlPlaneLog.log("fleet.stop.begin")
    fleetEpoch += 1  // invalidate any in-flight goOnline
    discoveryTask?.cancel()
    discoveryTask = nil
    linuxImageRefresher.stop()
    state = .stopping
    sync()
    // Stop fleets concurrently: under all-repos discovery there can be many
    // orchestrators, each stop() awaiting per-runner deregister calls — serial
    // teardown could overrun quit's 6 s deadline. Everything stays
    // main-actor-isolated; only the network waits overlap.
    let stops = orchestrators.values.map { orch in
      Task { @MainActor in await orch.stop(interruption: interruption) }
    }
    for stop in stops { await stop.value }
    // After the fleets, so the bridge stays up until every runner is gone.
    if let anchor = networkAnchor {
      networkAnchor = nil
      await Task.detached { anchor.stop() }.value
    }
    orchestrators.removeAll()
    fleetOS.removeAll()
    fleetRepo.removeAll()
    fleetFactories.removeAll()
    fleetBudget = nil
    launchGate = nil
    discoveredKeys.removeAll()
    discoveryQuietScans.removeAll()
    fleetControlPlanes.removeAll()
    sweptDiscoveredRepos.removeAll()
    // Each run wipes its own working copy; sweep again defensively.
    HostCleanup.purgeRuns()
    runners = []
    busyRunnerNames = []
    repoQueuedJobs = [:]
    watchedRepos = []
    repoPollFailing = []
    repoWaitingForCapacity = []
    repoLaunchFailure = [:]
    launchPauses = []
    repoLaunchPaused = [:]
    pendingRestart = false  // nothing live to be out of sync with
    errorBanner = nil  // a prior blocking error is moot once we're cleanly offline
    onlineStatus = nil
    state = .offline
    statusMessage = "Offline."
    ControlPlaneLog.log("fleet.stop.end")
    // Let the history write for any interrupted job land before a quit
    // replies (the file write takes milliseconds; quit caps teardown at 6 s).
    await lastHistorySave.value
  }

  /// Remove everything Mactions wrote to disk (cached agent + run files).
  func cleanUpHostFiles() {
    guard state == .offline else {
      statusMessage = "Go offline first."
      return
    }
    HostCleanup.purgeAll()
    statusMessage = "Removed the cached agent and all run files."
  }

  // MARK: All-repos discovery (scale-from-zero across every admin repo)

  /// While online with the plan's ALL-REPOS scope on, periodically scan the
  /// user's admin repos for queued jobs the DEFAULT platform configs could
  /// serve, lazily creating an orchestrator per matching `(repo, OS)` — and
  /// reaping it once its repo's queue goes quiet. Explicitly-configured repos
  /// are excluded: their own combos already poll.
  private func startDiscoveryIfNeeded(token: String, epoch myEpoch: Int) {
    discoveryTask?.cancel()
    discoveryTask = nil
    guard plan.isAllRepos else { return }
    // Snapshot the plan for this online generation: discovery's match set and
    // seeds must stay consistent with the factories goOnline armed. Defaults
    // edited while online are STAGED (noteDefaultsEdit → restart bar), not
    // half-applied to a live scan.
    let planSnapshot = plan
    discoveryWait.reset()
    discoveryTask = Task { [weak self] in
      while !Task.isCancelled {
        // Bound each scan with a watchdog. A scan makes serial network calls
        // (admin-repo list + per-repo queue polls); if one ever hangs past its
        // session timeout, awaiting it directly would freeze this SINGLE loop —
        // and thus ALL-OS provisioning — indefinitely (the 2026-06-21 stall).
        // Bounded GitHub timeouts (GitHubClient.boundedSession) make a real hang
        // unlikely; this makes it impossible to wedge the loop. A task GROUP
        // (not detached tasks) keeps the scan a CHILD of this loop, so go-offline
        // cancellation still propagates into it promptly; the loser of the race
        // (the hung scan, or the idle timer) is cancelled either way.
        await withTaskGroup(of: Bool.self) { group in
          group.addTask {
            await self?.discoveryScan(token: token, plan: planSnapshot, epoch: myEpoch)
            return true  // scan finished on its own
          }
          group.addTask {
            try? await Task.sleep(nanoseconds: 180_000_000_000)  // 3 min: ample for ≤50 repos
            return false  // watchdog fired first
          }
          let scanFinished = await group.next() ?? true
          // Going offline cancels both children, and the sleep then returns
          // first: that is a cancellation, not a hung scan.
          if !scanFinished, !Task.isCancelled {
            ControlPlaneLog.log("discovery.scan.watchdog_timeout", ["budgetSec": "180"])
          }
          group.cancelAll()
        }
        // A minute between scans, cut short when the network changes.
        guard let wait = self?.discoveryWait else { return }
        await wait.wait(seconds: 60)
      }
    }
  }

  private func discoveryScan(token: String, plan: FleetPlan, epoch myEpoch: Int) async {
    guard fleetEpoch == myEpoch, state == .online else { return }
    let scanStarted = Date()
    // Refresh the admin-repo list at most every 10 min — the lister sorts by
    // recent push, so the head of the list is the active tail of the account.
    if availableRepos.isEmpty
      || Date().timeIntervalSince(discoveryRepoListRefreshedAt) > 600
    {
      if let repos = try? await GitHubRepoLister(token: token).listAdminRepos() {
        guard fleetEpoch == myEpoch, state == .online else { return }
        availableRepos = repos
        discoveryRepoListRefreshedAt = Date()
      }
    }
    let explicit = Set(plan.repos.map { $0.repo.fullName })
    // Bound the sweep to the 50 most recently pushed repos: a queued job
    // implies fresh activity, so the active tail is where demand appears, and
    // the bound keeps worst-case quota predictable (idle 304s are free anyway).
    let candidates = Array(availableRepos.filter { !explicit.contains($0.fullName) }.prefix(50))
    // Each repo's SHARED control plane (created here for never-seen repos): the
    // probe and any orchestrators it spawns reuse one queued-jobs fetch per
    // tick window, and its ETag store makes idle re-polls free.
    var targets: [QueuedJobsPollTarget] = []
    for repo in candidates {
      let plane =
        fleetControlPlanes[repo.fullName]
        ?? SharedRepoControlPlane(
          inner: GitHubClient(owner: repo.owner, repo: repo.name, token: token))
      fleetControlPlanes[repo.fullName] = plane
      targets.append(QueuedJobsPollTarget(name: repo.fullName, plane: plane))
    }
    let repoByName = Dictionary(
      candidates.map { ($0.fullName, $0) }, uniquingKeysWith: { first, _ in first })
    // Four polls at a time, most recently pushed first, each answer handled
    // as it arrives, and never more than 90 s of waiting: serial polls on slow
    // Wi-Fi took 140-200 s, and the 180 s watchdog then cut the scan off
    // before its reap pass.
    let polling = startPollingQueuedJobs(targets, concurrency: 4, timeout: 90)
    defer { polling.cancel() }
    var matchedKeys: Set<String> = []
    // Repos whose queue poll FAILED or did not answer in time this scan:
    // unknown, not quiet — their discovered orchestrators must hold (the same
    // failed-poll-HOLD rule the orchestrator's own loop follows), not march
    // toward the quiet reap.
    var unknownRepos: Set<String> = []
    var answered: Set<String> = []
    var failedPolls = 0
    for await answer in polling.answers {
      guard fleetEpoch == myEpoch, state == .online, !Task.isCancelled else { return }
      answered.insert(answer.name)
      guard case .queued(let queued) = answer.poll else {
        unknownRepos.insert(answer.name)
        failedPolls += 1
        continue
      }
      guard !queued.isEmpty, let repo = repoByName[answer.name],
        let plane = fleetControlPlanes[repo.fullName]
      else { continue }
      for os in plan.discoveryMatches(for: queued) {
        let key = "\(repo.fullName)#\(os.rawValue)"
        matchedKeys.insert(key)
        guard orchestrators[key] == nil, let factory = fleetFactories[os],
          let budget = fleetBudget
        else { continue }
        // First touch of a discovered repo: sweep prior-session crash ghosts —
        // the analog of goOnline's explicit-repo sweep, which never covers
        // repos outside the plan. Gated to BEFORE the repo's first orchestrator
        // exists (a prefix sweep with live sibling runners would deregister
        // them out from under their combo).
        if !sweptDiscoveredRepos.contains(repo.fullName),
          !fleetRepo.values.contains(repo.fullName)
        {
          sweptDiscoveredRepos.insert(repo.fullName)
          await deregisterOrphanRunners(plane, includeOfflineMactionsRunners: true)
          guard fleetEpoch == myEpoch, state == .online else { return }
        }
        let seedConfig = plan.seed(for: os)
        let fleet = FleetConfig(
          owner: repo.owner, repo: repo.name, labels: seedConfig.labels,
          maxRunners: seedConfig.count)
        let orch = RunnerOrchestrator(
          controlPlane: plane, factory: factory, config: fleet, os: os, budget: budget,
          launchGate: launchGate)
        orch.onChange = { [weak self] in self?.scheduleSync() }
        orch.onRunFinished = { [weak self] record in self?.recordRun(record) }
        orchestrators[key] = orch
        fleetOS[key] = os
        fleetRepo[key] = repo.fullName
        discoveredKeys.insert(key)
        ControlPlaneLog.log("discovery.provision", ["key": key, "os": os.rawValue])
        await orch.start()
        // goOffline can land DURING start() — its teardown snapshot won't
        // include an orchestrator added after it ran, so roll this one back
        // ourselves or a live runner survives "Offline"/quit. The identity
        // check matters: stop() suspends, and a full goOffline→goOnline cycle
        // can re-create the SAME key with a NEW orchestrator before we resume —
        // blindly nil-ing the key would orphan the new generation's fleet.
        guard fleetEpoch == myEpoch, state == .online else {
          await orch.stop()
          if orchestrators[key] === orch {
            orchestrators[key] = nil
            fleetOS[key] = nil
            fleetRepo[key] = nil
          }
          discoveredKeys.remove(key)
          discoveryQuietScans[key] = nil
          return
        }
      }
    }
    guard fleetEpoch == myEpoch, state == .online, !Task.isCancelled else { return }
    // No answer before the deadline: unknown as well.
    let unfinished = candidates.filter { !answered.contains($0.fullName) }
    for repo in unfinished { unknownRepos.insert(repo.fullName) }
    // Reap discovered orchestrators whose repo went quiet — the decision per
    // key is the pure, unit-tested `discoveryReapDecision`: failed polls HOLD,
    // demand (this scan's match, the orchestrator's OWN last poll — which also
    // covers repos that fell out of the candidate window — or live runners)
    // RESETS, and only 2 consecutive genuinely-quiet scans reap.
    for key in Array(discoveredKeys) {
      guard fleetEpoch == myEpoch, state == .online else { return }
      guard let orch = orchestrators[key] else {
        discoveredKeys.remove(key)
        discoveryQuietScans[key] = nil
        continue
      }
      let repoName = fleetRepo[key] ?? ""
      let decision = discoveryReapDecision(
        matched: matchedKeys.contains(key) || orch.demand.queuedMatching > 0,
        // "Unknown" comes from EITHER probe: this scan's (unknownRepos) or the
        // orchestrator's own last poll — which also covers repos that fell out
        // of the candidate window and were not probed at all this scan.
        pollFailed: unknownRepos.contains(repoName) || orch.demand.lastPollFailed,
        liveRunners: orch.runners.count,
        quietScans: discoveryQuietScans[key] ?? 0)
      switch decision {
      case .hold:
        continue
      case .reset:
        discoveryQuietScans[key] = 0
      case .countQuiet(let quietScans):
        discoveryQuietScans[key] = quietScans
      case .reap:
        ControlPlaneLog.log("discovery.reap", ["key": key])
        await orch.stop()
        orchestrators[key] = nil
        fleetOS[key] = nil
        fleetRepo[key] = nil
        discoveredKeys.remove(key)
        discoveryQuietScans[key] = nil
        sync()
      }
    }
    ControlPlaneLog.log(
      "discovery.scan.end",
      [
        "candidates": String(candidates.count),
        "matched": String(matchedKeys.count),
        "pollFailed": String(failedPolls),
        "unfinished": String(unfinished.count),
        "orchestrators": String(orchestrators.count),
        "durationMs": String(Int(Date().timeIntervalSince(scanStarted) * 1000)),
      ])
  }

  // MARK: Windows runner (opt-in)

  /// True only if VMware Fusion is installed (the sole Windows backend — the
  /// PROVEN Win11-ARM path; `mactions-fusion-vm` helper + `vmrun`). Windows
  /// runners aren't offerable without it.
  var windowsBackendAvailable: Bool { WindowsVMProviderFactory.detectInstalledCLI() != nil }

  /// Run the prerequisite scan and publish it for the checklist. Cheap
  /// (filesystem probes only), so it's safe to call on `onAppear`.
  func refreshWindowsPreflight() {
    windowsPreflight = WindowsPreflight.detect()
  }

  /// Install ONLY the missing FREE prerequisites (the UUP-dump converter tools +
  /// xorriso for the no-prompt boot ISO) via Homebrew. NEVER installs a
  /// hypervisor — VMware Fusion is a manual Broadcom-portal download — and NEVER
  /// installs Homebrew itself (if `brew` is absent we point at brew.sh).
  /// Button-triggered only; the long-blocking `brew install` runs off the main
  /// actor so the popover stays responsive.
  func installWindowsFreePrerequisites() {
    guard state == .offline else {
      statusMessage = "Go offline first."
      return
    }
    guard !windowsPreflightBusy else { return }
    let report = windowsPreflight ?? WindowsPreflight.detect()
    windowsPreflight = report
    switch WindowsPreflight.installPlan(for: report) {
    case .homebrewMissing(let message):
      statusMessage = message
      return
    case .nothingToInstall:
      statusMessage = "All free Windows prerequisites are already installed."
      return
    case .install:
      break
    }
    windowsPreflightBusy = true
    statusMessage =
      "Installing free Windows prerequisites (ISO converter tools + xorriso via Homebrew)…"
    Task {
      let result = await Self.runFreeInstall(report)
      windowsPreflightBusy = false
      windowsPreflight = WindowsPreflight.detect()  // reflect what landed
      switch result {
      case .installed:
        statusMessage = "Installed the free Windows prerequisites."
      case .nothingToInstall:
        statusMessage = "All free Windows prerequisites are already installed."
      case .homebrewMissing(let message):
        statusMessage = message
      case .failed(let command, let stderr):
        statusMessage =
          "Install failed (`\(command)`): \(stderr.isEmpty ? "see Homebrew output" : stderr)"
      }
    }
  }

  /// Run the free-deps installer off the main actor (it shells out to `brew`).
  private nonisolated static func runFreeInstall(_ report: WindowsPreflight.Report) async
    -> WindowsPreflight.InstallResult
  {
    await Task.detached { WindowsPreflight.runInstall(for: report) }.value
  }

  /// The ONLY trigger for any Windows ISO download / base-image build. Nothing
  /// heavy ever happens automatically — this runs `scripts/prepare-windows-image`
  /// (which auto-downloads the latest Win11 ARM64 ISO if none is supplied, then
  /// builds the base VM) and surfaces progress in `statusMessage`.
  ///
  /// LONG: the conversion/install is multi-GB and multi-minute, but the Fusion
  /// flow is fully automated once prerequisites are present.
  /// `force: true` (the "Rebuild / update Windows image" button) skips the
  /// already-built fast-path and rebuilds from scratch — that's how a newer
  /// Windows build actually gets installed once `checkForWindowsImageUpdate`
  /// flags one. `force: false` (initial "Set up Windows runner") fast-paths when
  /// a ready base already exists, so a stray re-click doesn't re-download GBs.
  func setUpWindowsRunner(force: Bool = false) {
    guard state == .offline else {
      statusMessage = "Go offline first."
      return
    }
    guard !windowsSetupBusy else { return }
    guard let script = Self.prepareWindowsImageScript() else {
      statusMessage = "Couldn't find scripts/prepare-windows-image."
      return
    }
    let image = windowsBaseImage
    // FAST PATH (non-forced only): if the base VM exists AND is powered off, the
    // prep script has nothing useful to do — flip windowsImageReady on directly,
    // so a stray re-click doesn't re-trigger the multi-GB UUP download + ~30-40
    // min convert just to confirm a powered-off VM exists. A FORCED rebuild
    // (update to a newer Windows) deliberately skips this and rebuilds.
    if !force, let cli = WindowsVMProviderFactory.detectInstalledCLI(),
      WindowsVMProviderFactory.baseImagePoweredOff(name: image, cli: cli)
    {
      windowsImageReady = true
      saveConfig()
      clearWindowsUpdateNudge()
      statusMessage = "Windows base image '\(image)' is ready."
      return
    }
    // Preflight FIRST: auto-install the FREE brew-able prerequisites (the
    // UUP-dump converter tools + xorriso) before the ISO download / base-image
    // build. VMware Fusion itself is a MANUAL Broadcom-portal install (the guard
    // below stops with a hint if it's absent); if brew is absent we stop with
    // the brew.sh hint.
    let report = WindowsPreflight.detect()
    windowsPreflight = report
    windowsSetupBusy = true
    windowsSetupStep = .prerequisites
    windowsSetupDetail = nil
    windowsSetupFailure = nil  // a fresh attempt clears the last failure banner
    windowsSetupCancelled = false  // …and any prior cancel
    statusMessage = "Checking Windows prerequisites…"
    Task {
      // 1) Install missing FREE deps (off the main actor — it may shell out).
      if case .install = WindowsPreflight.installPlan(for: report) {
        statusMessage =
          "Installing free Windows prerequisites (ISO converter tools + xorriso via Homebrew)…"
        let install = await Self.runFreeInstall(report)
        windowsPreflight = WindowsPreflight.detect()
        switch install {
        case .installed, .nothingToInstall:
          break  // proceed to the build
        case .homebrewMissing(let message):
          statusMessage = message
          endWindowsSetup()
          return
        case .failed(let command, let stderr):
          statusMessage =
            "Couldn't install prerequisites (`\(command)`): \(stderr.isEmpty ? "see Homebrew output" : stderr)"
          endWindowsSetup()
          return
        }
      } else if case .homebrewMissing(let message) = WindowsPreflight.installPlan(for: report) {
        statusMessage = message
        endWindowsSetup()
        return
      }

      // 2) Confirm VMware Fusion is present before the long build.
      guard WindowsVMProviderFactory.detectInstalledCLI() != nil else {
        statusMessage =
          "VMware Fusion isn't installed. Get it free from the Broadcom portal (it's the proven Win11-ARM backend, and not brew-installable), then try again."
        endWindowsSetup()
        return
      }

      // 3) Build the base image. prepare-windows-image auto-resolves + downloads
      // the latest Win11 ARM64 ISO (UUP dump) when no --iso is passed, then
      // drives the base-VM build. The blocking shell-out runs off the main actor.
      statusMessage =
        "Setting up the Windows runner (downloading + building the base image — this takes a while)…"
      // Stream the prep scripts' phase markers into the live stepper as the build
      // runs. The continuation is Sendable (safe to yield from the script's drain
      // threads); we consume on the MainActor and advance the stepper forward-only.
      let (lines, continuation) = AsyncStream<String>.makeStream()
      let progress = Task { @MainActor in
        for await line in lines { self.applySetupProgress(line) }
      }
      // The persisted build options ride in as the env knobs the scripts already
      // honor — the GUI app's only way to set them.
      var extraEnv: [String: String] = [:]
      if windowsBuildShowsWindow { extraEnv["MACTIONS_BUILD_GUI"] = "1" }
      if windowsKeepFailedDisk { extraEnv["MACTIONS_KEEP_FAILED"] = "1" }
      let result = await Self.runPrepScript(script, name: image, extraEnv: extraEnv) {
        continuation.yield($0)
      }
      continuation.finish()
      _ = await progress.value
      // Persist the FULL build transcript to ~/.mactions/logs so a failure is
      // diagnosable from disk (survives the ephemeral clone; no Console.app
      // spelunking). Both success + failure, so a "succeeded but didn't verify"
      // case is inspectable too.
      let buildLog = HostCleanup.writeLog(
        name: "prepare-windows-image", stamp: Self.logStamp(),
        contents:
          "exit=\(result.map { String($0.status) } ?? "nil (could not launch)")\n\n"
          + "=== stdout ===\n\(result?.stdout ?? "")\n\n=== stderr ===\n\(result?.stderr ?? "")\n")
      windowsBuildLogPath = buildLog ?? windowsBuildLogPath
      endWindowsSetup()
      // User cancelled (powered off the build VM): the script fails with a
      // "powered off without sentinel" error, but that's expected — don't show it
      // as a failure. Cancel left the host clean (fusion-windows-base's teardown ran).
      if windowsSetupCancelled {
        windowsSetupCancelled = false
        windowsSetupFailure = nil
        windowsImageReady = false
        saveConfig()
        statusMessage =
          "Windows setup cancelled. The base image is unchanged — re-run Rebuild when ready."
        return
      }
      if let result, result.ok {
        // Exit 0 means the prep RAN, not that a bootable base VM exists — the
        // unattended OS install + bootstrap happen on the first headless boot.
        // Only flip ready when a powered-off base VM is actually verifiable, so
        // goOnline never clones a missing/running VM.
        let cli = WindowsVMProviderFactory.detectInstalledCLI()
        if let cli, WindowsVMProviderFactory.baseImagePoweredOff(name: image, cli: cli) {
          windowsImageReady = true
          saveConfig()
          // A just-built base IS the latest — drop any stale "newer build
          // available" nudge and reset the throttle so the next popover open
          // re-checks against the freshly recorded build rather than waiting 6h.
          clearWindowsUpdateNudge()
          let purgedBackups = await Task.detached { HostCleanup.purgeWindowsBaseBackups() }.value
          refreshWindowsBaseInfo()  // pick up the fresh build/recipe/health stamps
          statusMessage =
            "Windows base image '\(image)' is ready."
            + (purgedBackups > 0
              ? " Cleaned up \(purgedBackups) old base backup\(purgedBackups == 1 ? "" : "s")."
              : "")
        } else {
          windowsImageReady = false  // never persist a stale-true
          saveConfig()
          statusMessage =
            "Windows prep finished. Complete the one-time install per the printed steps, shut the VM down, then run \"Set up Windows runner\" again to confirm."
        }
      } else {
        refreshWindowsBaseInfo()
        // The script tags its own failures via die(): `error: <msg>`. Surface the
        // first such line (a concise human summary); never echo a raw Python
        // traceback or set -e abort into the one-line status — the full transcript
        // is the durable log written above.
        let stderr = result?.stderr ?? ""
        let errorLine =
          stderr
          .split(whereSeparator: \.isNewline)
          .map(String.init)
          .first { $0.hasPrefix("error: ") }
        let detail =
          errorLine.map {
            String($0.dropFirst("error: ".count)).trimmingCharacters(in: .whitespaces)
          }
          ?? "the prep script failed"
        // Most script errors already end in a period; don't print "re-run..".
        let sentence = detail.hasSuffix(".") ? detail : detail + "."
        // Classify: an upstream/network cause (UUP dump down, a 522) isn't the
        // user's setup and is safe to retry (the ~8 GB download resumes); a local
        // cause (missing tool, Fusion absent) is theirs to fix. Drives a tinted
        // banner in the Windows pane so a failed rebuild doesn't just silently
        // revert to the maintenance nudge.
        let transient = WindowsSetupProgress.isLikelyTransientFailure(result?.stderr ?? "")
        windowsSetupFailureIsExternal = transient
        windowsSetupFailure =
          transient
          ? "The last rebuild hit a transient issue (an upstream service / network blip, or the flaky Win11 OOBE handoff stalling) — not a problem with your Mac or setup. It's safe to retry. (\(detail))"
          : "The last rebuild failed: \(sentence)"
        statusMessage =
          (transient
            ? "Windows rebuild hit a transient issue — safe to retry."
            : "Windows setup failed: \(sentence)")
          + (buildLog.map { " Log: \($0)" } ?? "")
      }
    }
  }

  /// Run the (long-blocking) prep script off the main actor so the popover stays
  /// responsive, returning the result back on the caller's actor.
  /// Filename-safe timestamp for durable log names (no colons).
  static func logStamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd-HHmmss"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f.string(from: Date())
  }

  private nonisolated static func runPrepScript(
    _ script: String, name: String, extraEnv: [String: String] = [:],
    onLine: @escaping @Sendable (String) -> Void
  ) async -> Shell.Result? {
    await Task.detached {
      // A Finder/login-item launched .app inherits a launchd PATH WITHOUT
      // /opt/homebrew/bin, so the script's own `command -v` checks for python3 +
      // the converter tools (aria2c/cabextract/wimlib-imagex/mkisofs/chntpw) would
      // miss and it would die before downloading anything. Prepend the Homebrew
      // bins (matching Shell.which / WindowsPreflight) while preserving the rest
      // of the inherited env.
      var env = ProcessInfo.processInfo.environment
      let existing = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
      let have = Set(existing.split(separator: ":").map(String.init))
      let prepend = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        .filter { !have.contains($0) }
      env["PATH"] = (prepend + [existing]).joined(separator: ":")
      // The UI build options (show the VM window / keep a failed disk) ride in
      // as the env knobs the scripts already honor.
      for (key, value) in extraEnv { env[key] = value }
      // Stream the output (for the live stepper) while still capturing the full
      // transcript for the durable log.
      return try? Shell.runStreaming(script, ["--name", name], environment: env, onLine: onLine)
    }.value
  }

  /// Newest persisted `prepare-windows-image-*.log` transcript, so "View build
  /// log" still works after an app restart (the @Published path only covers the
  /// current session). The stamp is `yyyyMMdd-HHmmss`, so lexicographic order IS
  /// chronological order.
  private static func latestBuildLogPath() -> String? {
    let dir = HostCleanup.logsRoot()
    let files =
      (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return
      files
      .map(\.lastPathComponent)
      .filter { $0.hasPrefix("prepare-windows-image-") && $0.hasSuffix(".log") }
      .sorted()
      .last
      .map { dir.appendingPathComponent($0).path }
  }

  /// Fixed guest-provisioning transcript paths written by `fusion-windows-base`.
  /// These are removed at the start of each build and re-copied while VMware
  /// Tools is up, so if they exist they describe the latest attempt.
  private static func latestGuestBuildLogPath() -> String? {
    let dir = HostCleanup.logsRoot()
    for name in ["base-build-bootstrap.log", "base-build-bootstrap-timeout.log"] {
      let path = dir.appendingPathComponent(name).path
      if FileManager.default.fileExists(atPath: path) { return path }
    }
    return nil
  }

  /// Recompose the base summary line + guest-log pointer from the recorded
  /// build/recipe/health files. Cheap (three tiny file reads); called on launch,
  /// when the Setup pane appears, and after a successful build.
  func refreshWindowsBaseInfo() {
    var parts: [String] = []
    if let build = WindowsImage.recordedBaseImageBuild() { parts.append("Windows \(build)") }
    if let recipe = WindowsImage.recordedRecipeVersion() { parts.append("recipe v\(recipe)") }
    if let health = WindowsImage.recordedBaseHealth() {
      if let built = health.builtAt { parts.append("built \(built.prefix(10))") }
      if health.toolsUp { parts.append("VMware Tools ✓") }
      if let secs = health.elapsedSecs, secs >= 60 { parts.append("\(secs / 60) min build") }
      // Only surface the guest log while it actually exists (purge-able).
      windowsGuestLogPath =
        health.guestLogPath.flatMap {
          FileManager.default.fileExists(atPath: $0) ? $0 : nil
        } ?? Self.latestGuestBuildLogPath()
    } else {
      windowsGuestLogPath = Self.latestGuestBuildLogPath()
    }
    windowsBaseSummary = parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  /// Advance the live setup stepper from a line of build output (FORWARD-ONLY, so
  /// a duplicate/late marker can't regress it) and refresh the sub-status. Called
  /// on the MainActor as the prep scripts stream.
  private func applySetupProgress(_ line: String) {
    if let step = WindowsSetupProgress.step(for: line) {
      windowsSetupStep = max(windowsSetupStep ?? step, step)
    }
    if let detail = WindowsSetupProgress.detail(for: line) {
      windowsSetupDetail = detail
    }
  }

  /// Tear down the live setup indicator (the build finished or aborted). Paired
  /// with every exit from `setUpWindowsRunner` so the stepper never lingers.
  private func endWindowsSetup() {
    windowsSetupBusy = false
    windowsSetupStep = nil
    windowsSetupDetail = nil
  }

  /// Abort an in-progress base build from the UI. Powers off the build VM via `vmrun`
  /// — the same clean teardown `fusion-windows-base` runs on its own timeout: its watch
  /// loop sees the power-off, takes its failure path (restores the prior base, cleans
  /// up) and returns, so no processes are orphaned and the host is left as it was. The
  /// `windowsSetupCancelled` flag makes the result handler report a cancel, not a
  /// failure. Worth having: a wedged OOBE build otherwise has no in-app stop.
  func cancelWindowsSetup() {
    guard windowsSetupBusy, !windowsSetupCancelled else { return }
    windowsSetupCancelled = true
    windowsSetupDetail = "Cancelling — powering off the build VM…"
    let vmx = HostCleanup.mactionsRoot()
      .appendingPathComponent("fusion", isDirectory: true)
      .appendingPathComponent("\(windowsBaseImage).vmx").path
    Task.detached {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: WindowsPreflight.vmrunPath)
      p.arguments = ["-T", "fusion", "stop", vmx, "hard"]
      try? p.run()
      p.waitUntilExit()
    }
  }

  /// Drop any "needs rebuild" nudge and reset the throttle. Called right after a
  /// (re)build succeeds — the base now IS the latest build AND carries the current
  /// provisioning recipe, so a leftover nudge would be stale; clearing the
  /// throttle lets the next check recompute immediately instead of waiting out
  /// the 6h window.
  private func clearWindowsUpdateNudge() {
    windowsMaintenance = .upToDate
    windowsUpdateNotice = nil
    lastWindowsUpdateCheck = nil
    lastKnownLatestBuild = nil
    // A verified-ready base also clears any lingering failure banner (called from
    // both the fast-path + post-build success).
    windowsSetupFailure = nil
    windowsSetupFailureIsExternal = false
  }

  /// Recompute whether the base image needs a rebuild, and why. Two dimensions:
  ///   - PROVISIONING RECIPE staleness — a purely LOCAL file compare (recorded
  ///     recipe vs `WindowsImage.currentProvisioningRecipeVersion`). Surfaced
  ///     IMMEDIATELY on every `onAppear`, unthrottled, even offline — it's how a
  ///     bootstrap change (e.g. the MinGit→PortableGit/bash fix) reaches an
  ///     already-built base.
  ///   - OS BUILD staleness — needs a UUP-dump network call, so it stays
  ///     THROTTLED to 6h. A nil result (offline / not yet checked) never asserts
  ///     an OS update; it just leaves the recipe verdict standing.
  /// Pure compare + reason/notice logic lives in `WindowsImage`; this only wires
  /// it to the throttle + published state. Surfaced as the dedicated
  /// `windowsMaintenance`/`windowsUpdateNotice` (NOT `statusMessage` — see that
  /// property: this fires on every popover `onAppear`).
  func checkForWindowsImageUpdate() {
    guard windowsImageReady else {
      clearWindowsUpdateNudge()
      return
    }
    // Recipe dimension first — local, instant, every onAppear.
    applyMaintenance(
      WindowsImage.maintenanceReason(
        recordedBuild: WindowsImage.recordedBaseImageBuild(),
        recordedRecipe: WindowsImage.recordedRecipeVersion(),
        latestBuild: lastKnownLatestBuild))
    // OS dimension — networked, throttled.
    if let last = lastWindowsUpdateCheck, Date().timeIntervalSince(last) < 6 * 3600 { return }
    lastWindowsUpdateCheck = Date()
    Task {
      guard let latest = try? await WindowsImage.latestBuild() else { return }
      lastKnownLatestBuild = latest.build
      applyMaintenance(
        WindowsImage.maintenanceReason(
          recordedBuild: WindowsImage.recordedBaseImageBuild(),
          recordedRecipe: WindowsImage.recordedRecipeVersion(),
          latestBuild: latest.build))
    }
  }

  /// Apply a computed maintenance reason to published state: the structured
  /// reason (for UI branching) + the derived one-line notice (the banner text).
  private func applyMaintenance(_ reason: WindowsImage.MaintenanceReason) {
    windowsMaintenance = reason
    windowsUpdateNotice = WindowsImage.maintenanceNotice(for: reason)
  }

  /// Per-VM RAM footprint (GB) for the Windows budget: the base VMX's real
  /// `memsize` (which every linked clone inherits) when readable, else the
  /// default. Read off the main actor would be ideal, but it's a single tiny
  /// file read — cheap enough to do inline on the goOnline Task.
  nonisolated static func windowsPerVMGB(baseImage: String) -> Int {
    let vmx = HostCleanup.mactionsRoot()
      .appendingPathComponent("fusion", isDirectory: true)
      .appendingPathComponent("\(baseImage).vmx", isDirectory: false)
    if let contents = try? String(contentsOf: vmx, encoding: .utf8),
      let gb = WindowsVMBudget.perVMGB(fromVMX: contents)
    {
      return gb
    }
    return WindowsVMBudget.defaultPerVMGB
  }

  /// Locate `scripts/prepare-windows-image`. In `swift run` dev the cwd is the
  /// package root; in a bundled app it'd ship in Resources. Search both.
  static func prepareWindowsImageScript() -> String? {
    let candidates = [
      FileManager.default.currentDirectoryPath + "/scripts/prepare-windows-image",
      Bundle.main.path(forResource: "prepare-windows-image", ofType: nil) ?? "",
      Bundle.main.bundlePath + "/Contents/Resources/scripts/prepare-windows-image",
    ]
    return candidates.first { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) }
  }

  // MARK: Linux runner (opt-in)

  /// True if Apple `container` (macOS 26+) is installed. Linux runners aren't
  /// offerable without it. Presence-only, like `windowsBackendAvailable`.
  var linuxBackendAvailable: Bool { LinuxContainerProviderFactory.detectInstalledCLI() != nil }

  /// Human name of the detected container backend (for the preflight line), or
  /// `nil` if none is installed.
  var linuxBackendName: String? { LinuxContainerProviderFactory.detectInstalledCLI()?.displayName }

  /// Linux can be selected/armed when the persisted image gate is true and the
  /// latest live probe has not found a concrete blocker. `.unknown` is allowed
  /// so a fresh launch does not falsely dim a valid setup before the first probe
  /// finishes; go-online and Settings both refresh it.
  var linuxRunnerUsable: Bool {
    linuxImageReady && linuxBackendAvailable
      && (linuxAvailability == .unknown || linuxAvailability == .ready)
  }

  private var linuxRequestedByPlan: Bool {
    plan.enabledCombos().contains { $0.os == .linux }
      || (plan.isAllRepos && plan.defaultPlatforms.contains(RunnerOS.linux.rawValue))
  }

  var linuxAvailabilityIcon: String {
    switch linuxAvailability {
    case .runtimeMissing: return "shippingbox"
    case .daemonUnavailable: return "powerplug"
    case .imageMissing, .notSetUp: return "arrow.down.circle"
    case .unknown, .ready: return "checkmark.circle"
    }
  }

  var linuxAvailabilityLabel: String {
    switch linuxAvailability {
    case .unknown: return linuxImageReady ? "Not checked yet" : "Not set up"
    case .ready: return "Ready"
    case .notSetUp: return "Image not pulled"
    case .runtimeMissing: return "Apple container missing"
    case .daemonUnavailable: return "Daemon not running"
    case .imageMissing: return "Image missing locally"
    }
  }

  var linuxSetupButtonTitle: String {
    switch linuxAvailability {
    case .daemonUnavailable: return "Start / repair Linux setup"
    case .imageMissing, .notSetUp, .runtimeMissing, .unknown, .ready:
      return linuxImageReady ? "Check for a newer image" : "Pull runner image"
    }
  }

  var linuxAvailabilityNotice: String? {
    switch linuxAvailability {
    case .unknown, .ready:
      return nil
    case .notSetUp:
      return
        "Linux is enabled but the runner image has not been pulled on this Mac. Pull \(linuxRunnerImage) to run Linux jobs."
    case .runtimeMissing:
      return
        "Linux is enabled but Apple container is not installed or is unsupported on this macOS. Install Apple container (macOS 26+), then pull the runner image."
    case .daemonUnavailable:
      return
        "Linux is enabled but Apple container is installed and its daemon is not running. Open Linux setup to start it; if the image is still present, Mactions will skip the re-pull."
    case .imageMissing:
      return
        "Linux was set up before, but \(linuxRunnerImage) is no longer present locally. Re-pull the runner image to restore Linux jobs."
    }
  }

  var linuxSkipStatusReason: String {
    switch linuxAvailability {
    case .notSetUp:
      return "pull the runner image (Settings -> Linux)"
    case .runtimeMissing:
      return "install Apple container (Settings -> Linux)"
    case .daemonUnavailable:
      return "start Apple container (Settings -> Linux)"
    case .imageMissing:
      return "re-pull the runner image (Settings -> Linux)"
    case .unknown:
      return linuxImageReady
        ? "start Apple container or re-pull (Settings -> Linux)"
        : "pull the runner image (Settings -> Linux)"
    case .ready:
      return "check Linux setup (Settings -> Linux)"
    }
  }

  private func linuxAvailability(from readiness: LinuxContainerReadiness) -> LinuxAvailability {
    switch readiness {
    case .ready: return .ready
    case .daemonUnavailable: return .daemonUnavailable
    case .imageMissing: return .imageMissing
    }
  }

  private func applyLinuxAvailability(_ availability: LinuxAvailability) {
    linuxAvailability = availability
    if availability == .ready, !linuxImageReady {
      linuxImageReady = true
      saveConfig()
    } else if availability == .imageMissing, linuxImageReady {
      linuxImageReady = false
      saveConfig()
    }
  }

  /// Re-check Linux readiness for Settings/dashboard display. This is a live
  /// shell probe, so it runs off the main actor and writes only the summarized
  /// reason back to SwiftUI.
  func refreshLinuxAvailability() {
    guard linuxImageReady else {
      if linuxAvailability != .imageMissing {
        linuxAvailability = .notSetUp
      }
      return
    }
    guard let cli = LinuxContainerProviderFactory.detectInstalledCLI() else {
      linuxAvailability = .runtimeMissing
      return
    }
    let image = linuxRunnerImage
    Task {
      let (readiness, details) = await Task.detached { [cli, image] in
        let readiness = LinuxContainerProviderFactory.readiness(image: image, cli: cli)
        return (
          readiness, readiness.isReady ? LinuxImageUpdate.details(cli: cli, image: image) : nil
        )
      }.value
      applyLinuxAvailability(linuxAvailability(from: readiness))
      linuxImageDetails = details
    }
  }

  /// Whether the Settings button for the runner image can run now. Online it only
  /// checks for a newer image, beside the running fleet; a repair (the daemon, a
  /// missing image) still needs the fleet offline.
  var canUpdateLinuxRunnerImage: Bool {
    guard linuxBackendAvailable else { return false }
    if linuxAvailability.needsAction { return state == .offline }
    return !linuxImageChecking && (state == .offline || state == .online)
  }

  func updateLinuxRunnerImage() {
    guard state == .online, let cli = LinuxContainerProviderFactory.detectInstalledCLI() else {
      setUpLinuxRunner(force: !linuxAvailability.needsAction)
      return
    }
    linuxImageRefresher.checkNow(.init(cli: cli, image: linuxRunnerImage))
  }

  /// How the last check for a newer runner image went, for Settings.
  var linuxImageCheckLabel: String {
    if linuxImageChecking { return "Checking now…" }
    guard let linuxImageLastCheck else { return "Not since Mactions opened" }
    let when = linuxImageLastCheck.date.formatted(date: .abbreviated, time: .shortened)
    switch linuxImageLastCheck.outcome {
    case .upToDate: return "\(when), up to date"
    case .updated: return "\(when), updated"
    case .failed: return "\(when), failed"
    }
  }

  private func linuxImageCheckChanged() {
    linuxImageChecking = linuxImageRefresher.isChecking
    guard linuxImageLastCheck != linuxImageRefresher.lastCheck else { return }
    linuxImageLastCheck = linuxImageRefresher.lastCheck
    refreshLinuxAvailability()
  }

  /// Set up the Linux runner: confirm Apple container is up (starting it
  /// idempotently if needed), then pull the official runner image. FAST — the
  /// pull is seconds, not the Windows base build's 30–40 min, so the stepper is
  /// just verify-daemon → pull-image. `force: true` (the Settings button once the
  /// image is there) pulls even if the image is already recorded; `force: false` (the
  /// initial tile tap) fast-paths when the image is already present + daemon up.
  func setUpLinuxRunner(force: Bool = false) {
    guard state == .offline else {
      statusMessage = "Go offline first."
      return
    }
    // A check that was running when the fleet stopped may still be downloading. A
    // repair doesn't wait for it: a broken daemon can be what it is stuck on.
    guard !linuxSetupBusy, linuxAvailability.needsAction || !linuxImageChecking else { return }
    guard let cli = LinuxContainerProviderFactory.detectInstalledCLI() else {
      applyLinuxAvailability(.runtimeMissing)
      statusMessage =
        "Apple container not found. Install it from github.com/apple/container/releases (macOS 26+), then tap Linux again."
      return
    }
    let image = linuxRunnerImage
    linuxSetupBusy = true
    linuxSetupStep = .verifyDaemon
    linuxSetupDetail = nil
    linuxSetupFailure = nil
    // Quick `container` verbs get the provider's time limit; `system start`
    // took 6 s live, so it gets more. A wedged daemon then fails setup with a
    // message instead of leaving it "Setting up…" for good.
    let quick = LinuxContainerProvider.commandTimeout
    Task {
      // FAST PATH (non-forced): image already present + daemon up → flip ready
      // directly, so a stray re-tap doesn't re-pull. A forced "update image"
      // deliberately re-pulls. Off the main actor: it runs two `container`
      // commands, and on the main actor a wedged daemon froze the window.
      if !force {
        let ready = await Task.detached {
          LinuxContainerProviderFactory.ready(image: image, cli: cli)
        }.value
        if ready {
          applyLinuxAvailability(.ready)
          saveConfig()
          linuxSetupFailure = nil
          statusMessage = "Linux runner image '\(image)' is ready (\(cli.displayName))."
          endLinuxSetup()
          return
        }
      }
      statusMessage = "Setting up the Linux runner…"
      // 1) Ensure the daemon is up; start it if down via `container system start`.
      //    Off the main actor; these can block briefly.
      var daemonUp = await Task.detached {
        (try? Shell.run(cli.executable, cli.daemonStatusArgs(), timeout: quick))?.ok ?? false
      }.value
      if !daemonUp {
        linuxSetupDetail = "Starting the container daemon…"
        let startArgs = cli.daemonStartArgs()
        await Task.detached {
          _ = try? Shell.run(cli.executable, startArgs, timeout: 120)
        }.value
        daemonUp = await Task.detached {
          (try? Shell.run(cli.executable, cli.daemonStatusArgs(), timeout: quick))?.ok ?? false
        }.value
      }
      guard daemonUp else {
        linuxSetupFailureIsExternal = false
        applyLinuxAvailability(.daemonUnavailable)
        linuxSetupFailure =
          "\(cli.displayName) isn't running and couldn't be started. Start it manually, then retry."
        statusMessage = "Linux setup failed: Apple container not running."
        endLinuxSetup()
        return
      }

      // 1b) One-time backend prep: Apple `container` needs a default Linux kernel
      // installed before any container can run (`system start` only prompts for
      // it). Runs only when needed so the non-idempotent kernel download isn't
      // repeated. Slow (~one download).
      if cli.daemonPrepareNeeded() {
        linuxSetupDetail = "Installing the Apple container kernel (one-time)…"
        _ = await Task.detached { try? Shell.run(cli.executable, cli.daemonPrepareArgs()) }.value
      }

      // If this repair was only needed because the daemon was down, don't make
      // the user pay a registry pull: once the daemon is up, a present image is
      // enough to restore Linux readiness.
      if !force {
        let imagePresent = await Task.detached { [cli, image] in
          (try? Shell.run(cli.executable, cli.imageInspectArgs(image: image), timeout: quick))?.ok
            ?? false
        }.value
        if imagePresent {
          LinuxRunnerImage.recordImageRef(image)
          applyLinuxAvailability(.ready)
          linuxImageReady = true
          saveConfig()
          linuxSetupFailure = nil
          statusMessage = "Linux runner image '\(image)' is ready (\(cli.displayName))."
          endLinuxSetup()
          return
        }
      }

      // 2) Pull the runner image, streaming progress into the live stepper.
      linuxSetupStep = .pullImage
      let before = await Task.detached { LinuxImageUpdate.details(cli: cli, image: image) }.value
      let (lines, continuation) = AsyncStream<String>.makeStream()
      let progress = Task { @MainActor in
        for await line in lines { self.applyLinuxSetupProgress(line) }
      }
      let result = await Self.runLinuxImagePull(cli, image: image) { continuation.yield($0) }
      continuation.finish()
      _ = await progress.value

      // Persist the pull transcript so a failure is diagnosable from disk.
      let pullLog = HostCleanup.writeLog(
        name: "linux-image-pull", stamp: Self.logStamp(),
        contents:
          "image=\(image)\nexit=\(result.map { String($0.status) } ?? "nil (could not launch)")\n\n"
          + "=== stdout ===\n\(result?.stdout ?? "")\n\n=== stderr ===\n\(result?.stderr ?? "")\n")
      linuxBuildLogPath = pullLog ?? linuxBuildLogPath
      endLinuxSetup()

      let (isReady, after) = await Task.detached {
        (
          LinuxContainerProviderFactory.ready(image: image, cli: cli),
          LinuxImageUpdate.details(cli: cli, image: image)
        )
      }.value
      linuxImageDetails = after
      if let result, result.ok, isReady {
        let replaced = before != nil && before?.digest != after?.digest
        linuxImageRefresher.recordCheck(replaced ? .updated : .upToDate)
        // Offline, so no runner can be starting from the replaced image.
        if replaced { Task.detached { LinuxImageUpdate.cleanUp(cli: cli) } }
        LinuxRunnerImage.recordImageRef(image)
        applyLinuxAvailability(.ready)
        linuxImageReady = true
        saveConfig()
        linuxSetupFailure = nil
        statusMessage = "Linux runner image '\(image)' is ready (\(cli.displayName))."
      } else {
        // A failed update leaves the image that was there, so Linux stays usable;
        // only a Mac without one loses it (never persist a stale-true).
        linuxImageReady = isReady
        saveConfig()
        applyLinuxAvailability(isReady ? .ready : .notSetUp)
        // Classify: a registry/network blip isn't the user's setup and is safe to
        // retry; a local cause (daemon/runtime) is theirs to fix.
        let transient = LinuxSetupProgress.isLikelyTransientFailure(result?.stderr ?? "")
        linuxSetupFailureIsExternal = transient
        linuxSetupFailure =
          transient
          ? "The image pull hit a transient registry/network issue — not a problem with your Mac or setup. It's safe to retry."
          : "Couldn't pull the runner image '\(image)'. Check Apple container and try again."
        statusMessage =
          (transient
            ? "Linux image pull hit a transient issue — safe to retry."
            : "Linux setup failed — see the pull log.")
          + (pullLog.map { " Log: \($0)" } ?? "")
      }
    }
  }

  /// Tear down the live Linux setup indicator. Paired with every exit from
  /// `setUpLinuxRunner` so the stepper never lingers.
  private func endLinuxSetup() {
    linuxSetupBusy = false
    linuxSetupStep = nil
    linuxSetupDetail = nil
  }

  /// Advance the Linux setup stepper from a line of pull output (FORWARD-ONLY) and
  /// refresh the sub-status. Called on the MainActor as the pull streams.
  private func applyLinuxSetupProgress(_ line: String) {
    if let step = LinuxSetupProgress.step(for: line) {
      linuxSetupStep = max(linuxSetupStep ?? step, step)
    }
    if let detail = LinuxSetupProgress.detail(for: line) {
      linuxSetupDetail = detail
    }
  }

  /// Run the image pull off the main actor, streaming combined output to `onLine`
  /// (for the live stepper) while capturing the full transcript for the log.
  private nonisolated static func runLinuxImagePull(
    _ cli: LinuxContainerCLI, image: String, onLine: @escaping @Sendable (String) -> Void
  ) async -> Shell.Result? {
    await Task.detached {
      try? Shell.runStreaming(cli.executable, cli.pullArgs(image: image), onLine: onLine)
    }.value
  }

  /// Newest persisted `linux-image-pull-*.log`, so "View pull log" still works
  /// after an app restart (the @Published path only covers the current session).
  private static func latestLinuxPullLogPath() -> String? {
    let dir = HostCleanup.logsRoot()
    let files =
      (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return
      files
      .map(\.lastPathComponent)
      .filter { $0.hasPrefix("linux-image-pull-") && $0.hasSuffix(".log") }
      .sorted()
      .last
      .map { dir.appendingPathComponent($0).path }
  }

  // MARK: Run history + capacity (dashboard window)

  /// Serializes history writes. Each `persistHistory` chains its save after the
  /// previous one's, so saves run in submission order (= main-actor record order)
  /// and the newest snapshot is always written last — two near-simultaneous runner
  /// exits can't let a stale snapshot win the file write. Main-actor state, so no
  /// locking. (The in-memory `runHistory` is the source of truth during a session;
  /// disk is only read on launch.)
  private var lastHistorySave = Task<Void, Never> {}

  /// Append a finished run to history (newest first), cap it, and persist off the
  /// main actor. Called on the main actor from an orchestrator's `onRunFinished`.
  private func recordRun(_ record: RunRecord) {
    runHistory.insert(record, at: 0)
    if runHistory.count > RunHistoryStore.maxRecords {
      let overflow = runHistory.count - RunHistoryStore.maxRecords
      let removedIDs = runHistory.suffix(overflow).map(\.id)
      runHistory.removeLast(overflow)
      for id in removedIDs {
        jobLogs.removeValue(forKey: id)
        jobLogRecency.removeAll { $0 == id }
        jobLogRequestGeneration.removeValue(forKey: id)
      }
    }
    persistHistory()
    // Correlate promptly even when the History pane is closed, then persist the
    // stable GitHub job id. That makes logs a direct lookup after relaunch rather
    // than depending on the run still being inside GitHub's recent first page.
    Task { @MainActor [weak self] in await self?.resolveRecentConclusions() }
  }

  /// Delete only the history offered by the confirmation, preserving any runs
  /// that finished while it was open and their in-flight log/conclusion lookups.
  func clearRunHistory(_ request: RunHistoryClearRequest) {
    runHistory = request.remaining(in: runHistory)
    for id in request.ids {
      jobLogs.removeValue(forKey: id)
      jobLogRequestGeneration.removeValue(forKey: id)
    }
    jobLogRecency.removeAll { request.ids.contains($0) }
    // Late responses for removed IDs fail isCurrentJobLogRequest / updateRun's
    // membership guards. A global epoch bump would strand retained log loads.
    persistHistory()
  }

  /// Persist the current history off the main actor, serialized behind any
  /// in-flight save (see `lastHistorySave`).
  private func persistHistory() {
    let snapshot = runHistory
    let previous = lastHistorySave
    lastHistorySave = Task.detached {
      _ = await previous.value  // run strictly after the prior save
      RunHistoryStore.save(snapshot)
    }
  }

  /// Open `~/.mactions/logs` in Finder — where durable build/run transcripts and
  /// the history JSON live. Creates it first so the reveal never no-ops.
  func revealLogsInFinder() {
    let dir = HostCleanup.logsRoot()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    NSWorkspace.shared.open(dir)
  }

  /// A read-only capacity snapshot for the dashboard: the budgets `goOnline`
  /// uses (host RAM, the Windows VM cap, the macOS cap as of the last
  /// free-disk reading), plus live runner counts — NOT live per-VM memory
  /// sampling (that's a later phase). Computed on demand from cached values
  /// only: views read it on every render, so it must never touch the disk.
  struct CapacitySnapshot {
    let hostRAMBytes: UInt64
    /// Soft host-wide admission cap for bare-host macOS runner processes.
    let macOSMaxConcurrentRunners: Int
    let windowsPerVMGB: Int
    /// Max concurrent Windows VMs the budget allows (0 if no image / too little
    /// RAM). Mirrors what `goOnline` enforces.
    let windowsMaxConcurrentVMs: Int
    /// Max concurrent Linux containers the host budget allows (0 if the runner
    /// image/runtime is not ready, or the host is too constrained).
    let linuxMaxConcurrentContainers: Int
    let liveMacRunners: Int
    let liveWindowsRunners: Int
    /// RAM the *currently live* Windows VMs are budgeted to use (count × per-VM).
    var windowsCommittedGB: Int { liveWindowsRunners * windowsPerVMGB }
  }

  /// Cached per-VM RAM footprint (GB) so `capacity` — read during view renders —
  /// never does file IO on the main thread. The VMX read happens on a detached
  /// task; refreshed on launch + when the dashboard appears.
  @Published private(set) var windowsPerVMGBCached = WindowsVMBudget.defaultPerVMGB

  func refreshWindowsPerVMGB() {
    let image = windowsBaseImage
    Task {
      let gb = await Task.detached { Self.windowsPerVMGB(baseImage: image) }.value
      windowsPerVMGBCached = gb
    }
  }

  var capacity: CapacitySnapshot {
    let perVM = windowsPerVMGBCached
    let ram = ProcessInfo.processInfo.physicalMemory
    return CapacitySnapshot(
      hostRAMBytes: ram,
      macOSMaxConcurrentRunners: macOSBudget.maxConcurrentRunners,
      windowsPerVMGB: perVM,
      windowsMaxConcurrentVMs: windowsImageReady
        ? WindowsVMBudget.maxConcurrentVMs(physicalMemoryBytes: ram, perVMGB: perVM)
        : 0,
      linuxMaxConcurrentContainers: linuxRunnerUsable
        ? LinuxContainerBudget.effectiveMaxConcurrentContainers(
          physicalMemoryBytes: ram,
          activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount)
        : 0,
      liveMacRunners: runners.filter { $0.os == .macOS }.count,
      liveWindowsRunners: runners.filter { $0.os == .windows }.count)
  }

  /// Free disk on the volume holding `url`. Takes 10–30 ms (measured
  /// 2026-11-02), so call it off the main actor (`sampleAvailableStorage`).
  nonisolated static func availableStorageBytes(
    for url: URL, fileManager: FileManager = .default
  ) -> UInt64? {
    var probe = url
    while !fileManager.fileExists(atPath: probe.path) {
      let parent = probe.deletingLastPathComponent()
      guard parent.path != probe.path else { break }
      probe = parent
    }
    if let values = try? probe.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey
    ]),
      let capacity = values.volumeAvailableCapacityForImportantUsage
    {
      return UInt64(max(0, capacity))
    }
    guard let attrs = try? fileManager.attributesOfFileSystem(forPath: probe.path),
      let free = attrs[.systemFreeSize] as? NSNumber
    else { return nil }
    return free.uint64Value
  }

  // MARK: macOS budget (follows free disk)

  /// The macOS admission budget from RAM, cores and the last free-disk
  /// reading. `capacity` and the inspector read it, so a render never touches
  /// the disk; while online, the live `HostBudget` follows it.
  @Published private(set) var macOSBudget = AppState.macOSAssessment(
    availableStorageBytes: nil, runnersInUse: 0)
  private var lastAvailableStorageBytes: UInt64?
  private var storageSamplingTask: Task<Void, Never>?

  nonisolated static func macOSAssessment(
    availableStorageBytes: UInt64?, runnersInUse: Int
  ) -> MacOSLocalBudget.Assessment {
    MacOSLocalBudget.assess(
      physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
      activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
      availableStorageBytes: availableStorageBytes,
      runnersInUse: runnersInUse)
  }

  /// Free disk moves the macOS budget, so re-read it every 30 s while the
  /// fleet is up (the live ledger follows it) or the dashboard is open (the
  /// inspector shows it). Called on every fleet state and window visibility
  /// change. Idempotent.
  private func updateStorageSampling() {
    guard state != .offline || dashboardVisible else {
      storageSamplingTask?.cancel()
      storageSamplingTask = nil
      return
    }
    guard storageSamplingTask == nil else { return }
    storageSamplingTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { break }
        await self.sampleAvailableStorage()
        try? await Task.sleep(nanoseconds: 30_000_000_000)
      }
    }
  }

  /// Read free disk off the main actor, then apply it here.
  private func sampleAvailableStorage() async {
    let bytes = await Task.detached {
      Self.availableStorageBytes(for: HostCleanup.mactionsRoot())
    }.value
    lastAvailableStorageBytes = bytes
    refreshMacOSBudget()
  }

  /// Recompute the macOS budget from the last free-disk reading. While macOS
  /// is armed, the live ledger's limit follows it: a raise nudges the macOS
  /// fleets so a job waiting for disk space starts now rather than at its
  /// next tick, and a cut admits nothing new while running jobs finish.
  private func refreshMacOSBudget() {
    let assessment = Self.macOSAssessment(
      availableStorageBytes: lastAvailableStorageBytes,
      runnersInUse: fleetBudget?.inUse(.macOS) ?? 0)
    if assessment != macOSBudget { macOSBudget = assessment }
    if fleetFactories[.macOS] != nil, let budget = fleetBudget {
      let limit = budget.limit(for: .macOS) ?? 0
      if limit != assessment.maxConcurrentRunners {
        budget.setLimit(assessment.maxConcurrentRunners, for: .macOS)
        ControlPlaneLog.log(
          "budget.limit_changed",
          [
            "os": RunnerOS.macOS.rawValue, "from": String(limit),
            "to": String(assessment.maxConcurrentRunners),
            "freeGB": assessment.availableStorageGB.map(String.init) ?? "unknown",
          ])
        if assessment.maxConcurrentRunners > limit { nudgeFleets(os: .macOS) }
      }
    }
    refreshOnlineStatusLine()
  }

  /// The macOS part of the online status line: nil unless the budget sits
  /// below what the plan could ask for (`requested`, Σ per-combo caps).
  private func macOSStatusNote(requested: Int) -> String? {
    let budget = macOSBudget
    guard requested > 0, budget.maxConcurrentRunners < requested else { return nil }
    if budget.hardwareMaxConcurrentRunners == 0 {
      return "macOS off — this Mac's \(budget.limitedBy == .cpu ? "CPU" : "RAM") can't safely "
        + "run a macOS job."
    }
    let freeGB = budget.availableStorageGB ?? 0
    if budget.maxConcurrentRunners == 0 {
      return "macOS waiting for disk space — \(freeGB) GB free, a macOS job needs "
        + "\(budget.storageGBForNextRunner) GB."
    }
    let why: String
    switch budget.limitedBy {
    case .memory: why = "RAM budget"
    case .cpu: why = "CPU budget"
    case .storage: why = "\(freeGB) GB of disk free"
    }
    return "macOS capped at \(budget.maxConcurrentRunners)/\(requested) (\(why))."
  }

  // MARK: Live memory sampling (dashboard Memory tab)

  /// Rolling buffer of live memory readings for the gauge + sparkline. Sampled
  /// ONLY while the dashboard window is open (started/stopped by the window
  /// controller), so there's no background cost when nobody's watching.
  @Published private(set) var memorySamples: [MemorySample] = []
  static let maxMemorySamples = 120

  var latestMemory: MemorySample? { memorySamples.last }

  private var memorySamplingTask: Task<Void, Never>?

  /// The AppKit window is retained after close, so SwiftUI disappearance alone
  /// cannot own dashboard polling or memory sampling.
  @Published private(set) var dashboardVisible = false

  func setDashboardVisible(_ visible: Bool) {
    guard dashboardVisible != visible else { return }
    dashboardVisible = visible
    if visible { startMemorySampling() } else { stopMemorySampling() }
    updateStorageSampling()
  }

  /// Start the live memory sampler. Driven by the dashboard window opening (see
  /// `DashboardWindowController`) rather than SwiftUI view lifecycle: the window is
  /// reused (`isReleasedWhenClosed = false`), so a view-anchored `.task` wouldn't
  /// reliably stop on close. Idempotent.
  func startMemorySampling() {
    guard memorySamplingTask == nil else { return }
    memorySamplingTask = Task { [weak self] in
      while !Task.isCancelled {
        // The ps + Mach sampling runs on a detached task; the `await` SUSPENDS the
        // main actor (never blocks it) and we only publish the result here.
        let sample = await Task.detached {
          MemorySampler.sample(runsRootPath: HostCleanup.runsRoot().path)
        }
        .value
        guard let self, !Task.isCancelled else { break }
        self.appendMemorySample(sample)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
      }
    }
  }

  /// Stop the live memory sampler (window closed).
  func stopMemorySampling() {
    memorySamplingTask?.cancel()
    memorySamplingTask = nil
  }

  private func appendMemorySample(_ sample: MemorySample) {
    memorySamples.append(sample)
    if memorySamples.count > Self.maxMemorySamples {
      memorySamples.removeFirst(memorySamples.count - Self.maxMemorySamples)
    }
  }

  // MARK: GitHub Actions logs (inline, on-demand)

  /// In-app log view state for a past run, keyed by the runner name
  /// (`RunRecord.id`). Each ephemeral runner ran exactly one job, so this maps
  /// one run → one job's log.
  enum JobLogState: Sendable, Equatable {
    case loading
    /// GitHub knows the job but has not published its downloadable log yet.
    /// Kept distinct from an empty successful response so recent jobs can retry.
    case notReady(job: WorkflowJob)
    case loaded(job: WorkflowJob?, lines: [String])
    case unavailable(String)
  }
  @Published var jobLogs: [String: JobLogState] = [:]

  /// Parsed logs can be large. Keep only a small LRU working set instead of
  /// retaining every log the user has opened during a long dashboard session.
  private static let maxCachedJobLogs = 8
  private var jobLogRecency: [String] = []

  /// Logical request generations prevent canceled / superseded work from
  /// publishing after a selection, auth account, or history reset changed.
  private var authRequestEpoch = 0
  private var historyRequestEpoch = 0
  private var jobLogRequestGeneration: [String: Int] = [:]
  private var runnerJobRequestGeneration: [String: Int] = [:]
  private var conclusionResolutionGeneration = 0
  private var busyRefreshGeneration = 0

  private func touchJobLog(_ id: String) {
    jobLogRecency.removeAll { $0 == id }
    jobLogRecency.append(id)
  }

  private func setJobLog(_ state: JobLogState, for id: String) {
    touchJobLog(id)
    jobLogs[id] = state
    while jobLogRecency.count > Self.maxCachedJobLogs {
      let evicted = jobLogRecency.removeFirst()
      jobLogs.removeValue(forKey: evicted)
    }
  }

  /// Live-job lookup state for a currently-online runner, keyed by runner name.
  /// Used to show the running job's step checklist (GitHub doesn't expose a live
  /// log stream, but the Jobs API returns per-step status).
  enum RunnerJobState: Sendable, Equatable {
    case loading
    /// GitHub's runner API reports the runner busy, but the jobs API hasn't
    /// published the matching job/steps yet (normal indexing lag right after a
    /// job is assigned). Distinct from `.notFound` so the detail pane shows a
    /// "running" state matching the spinner instead of "No job running".
    case running
    case found(WorkflowJob)
    case notFound
    /// The Actions API call failed (e.g. the token lacks `Actions: read`). Carries
    /// the user-facing reason so the pane explains it instead of looking idle.
    case error(String)
  }
  @Published var runnerJobs: [String: RunnerJobState] = [:]

  /// Keep one Actions client per repo so its ETag store survives the dashboard's
  /// 4-second refresh loop. Reconstructing a client on every tick discarded the
  /// conditional-request cache and forced full responses each time.
  private var actionsClients: [String: GitHubClient] = [:]
  private static let maxActionsClients = 64
  private var actionsClientRecency: [String] = []

  private static func isCancellation(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
  }

  private func isCurrentJobLogRequest(
    id: String, generation: Int, authEpoch: Int, historyEpoch: Int
  ) -> Bool {
    !Task.isCancelled
      && authRequestEpoch == authEpoch
      && historyRequestEpoch == historyEpoch
      && jobLogRequestGeneration[id] == generation
      && runHistory.contains { $0.id == id }
  }

  /// Tokens can change without restarting the app. Drop API clients (which retain
  /// the old token) and any token-scoped fetched state immediately on auth changes.
  private func resetActionsCaches() {
    authRequestEpoch += 1
    historyRequestEpoch += 1
    conclusionResolutionGeneration += 1
    busyRefreshGeneration += 1
    actionsClients = [:]
    actionsClientRecency = []
    jobLogs = [:]
    jobLogRecency = []
    jobLogRequestGeneration = [:]
    runnerJobRequestGeneration = [:]
    runnerJobs = [:]
    busyRunnerNames = []
  }

  private func client(forRepo repo: String) -> GitHubClient? {
    guard let token = TokenStore.load() else { return nil }
    if let cached = actionsClients[repo], cached.token == token {
      actionsClientRecency.removeAll { $0 == repo }
      actionsClientRecency.append(repo)
      return cached
    }
    let parts = repo.split(separator: "/")
    guard parts.count == 2 else { return nil }
    let client = GitHubClient(owner: String(parts[0]), repo: String(parts[1]), token: token)
    actionsClients[repo] = client
    actionsClientRecency.removeAll { $0 == repo }
    actionsClientRecency.append(repo)
    while actionsClientRecency.count > Self.maxActionsClients {
      actionsClients.removeValue(forKey: actionsClientRecency.removeFirst())
    }
    return client
  }

  /// Fetch (and cache) a past run's GitHub Actions job log for inline display.
  /// Correlates by the unique runner name, then downloads the job log. Cheap to
  /// re-call: returns the cached result unless `force`.
  func loadJobLog(for record: RunRecord, force: Bool = false) async {
    if !force, let state = jobLogs[record.id], case .loaded = state {
      touchJobLog(record.id)
      return
    }
    guard runHistory.contains(where: { $0.id == record.id }) else { return }
    guard let client = client(forRepo: record.repo) else {
      setJobLog(.unavailable("Sign in to GitHub to fetch logs."), for: record.id)
      return
    }
    let generation = (jobLogRequestGeneration[record.id] ?? 0) + 1
    jobLogRequestGeneration[record.id] = generation
    let authEpoch = authRequestEpoch
    let historyEpoch = historyRequestEpoch
    setJobLog(.loading, for: record.id)
    // `findJob` / `fetchJobLog` are nonisolated async, so they run OFF the main
    // actor (the awaits suspend it, never block) AND respect cancellation: closing
    // the dashboard cancels this `.task`, which cancels the in-flight URLSession
    // calls. (Task.detached would have detached from that cancellation.)
    let job: WorkflowJob?
    do {
      let persistedJobId = runHistory.first(where: { $0.id == record.id })?.githubJobId
      if let persistedJobId {
        job = try await client.getJob(jobId: persistedJobId, etagged: true)
      } else {
        job = try await client.findJob(
          runnerName: record.id, since: record.startedAt, until: record.endedAt,
          etagged: true)
      }
    } catch {
      if Self.isCancellation(error)
        || !isCurrentJobLogRequest(
          id: record.id, generation: generation, authEpoch: authEpoch,
          historyEpoch: historyEpoch)
      {
        return
      }
      // A hard Actions-read failure (e.g. missing `Actions: read` scope) — surface
      // the real reason instead of an indexing-miss message. Leave `jobConclusion`
      // untouched so the row self-heals once access is fixed.
      setJobLog(.unavailable(Self.actionsErrorMessage(error)), for: record.id)
      return
    }
    guard
      isCurrentJobLogRequest(
        id: record.id, generation: generation, authEpoch: authEpoch,
        historyEpoch: historyEpoch)
    else { return }
    guard let job else {
      setJobLog(
        .unavailable(
          "No matching job found on GitHub — it may have expired, or GitHub hasn't indexed it yet."),
        for: record.id)
      // Leave `jobConclusion` untouched: a transient indexing miss must not get
      // stamped as a permanent state — the row keeps its honest provisional status
      // and self-heals on the next fetch.
      return
    }
    // Persist both the stable direct-lookup id and TRUE result. Future refreshes
    // and app launches no longer need a recent-runs sweep for this record.
    updateRun(record.id, from: job)
    do {
      let text = try await client.fetchJobLog(jobId: job.id)
      guard
        isCurrentJobLogRequest(
          id: record.id, generation: generation, authEpoch: authEpoch,
          historyEpoch: historyEpoch)
      else { return }
      let lines = await splitLines(text)
      guard
        isCurrentJobLogRequest(
          id: record.id, generation: generation, authEpoch: authEpoch,
          historyEpoch: historyEpoch)
      else { return }
      setJobLog(.loaded(job: job, lines: lines), for: record.id)
    } catch let GitHubClient.ClientError.http(code, _) where code == 404 {
      guard
        isCurrentJobLogRequest(
          id: record.id, generation: generation, authEpoch: authEpoch,
          historyEpoch: historyEpoch)
      else { return }
      // We successfully read the job, so this 404 is the log endpoint's normal
      // "not ready / expired" response — not a missing Actions-read scope. Only
      // a freshly-finished run is retryable; an old retained row must not claim
      // GitHub is still preparing a log that has actually expired or been deleted.
      if Date().timeIntervalSince(record.endedAt) < 5 * 60 {
        setJobLog(.notReady(job: job), for: record.id)
      } else {
        setJobLog(
          .unavailable(
            "The job was found, but its log is no longer downloadable (it expired or the run was deleted)."
          ),
          for: record.id)
      }
    } catch {
      if Self.isCancellation(error)
        || !isCurrentJobLogRequest(
          id: record.id, generation: generation, authEpoch: authEpoch,
          historyEpoch: historyEpoch)
      {
        return
      }
      // Network/rate-limit/server failures are not empty logs. Keep them visible
      // and retryable so a transient outage never masquerades as deleted output.
      setJobLog(
        .unavailable("Couldn't download this job's log: \(error.localizedDescription)"),
        for: record.id)
    }
  }

  /// Persist the stable GitHub job id and its current true conclusion together.
  /// No-ops when unchanged so ETagged settlement polls never churn the file.
  private func updateRun(_ id: String, from job: WorkflowJob) {
    guard let i = runHistory.firstIndex(where: { $0.id == id }) else { return }
    let conclusion = RunRecord.JobConclusion.resolve(
      status: job.status, conclusion: job.conclusion, exitStatus: runHistory[i].exitStatus)
    guard runHistory[i].githubJobId != job.id || runHistory[i].jobConclusion != conclusion
    else { return }
    runHistory[i].githubJobId = job.id
    runHistory[i].jobConclusion = conclusion
    persistHistory()
  }

  /// Back-fill conclusions for the most recent unresolved runs so History rows
  /// show the true status without opening each one. Bounded + on-demand (driven by
  /// the History pane's `.task`), never a poller. Batched per repo: one recent-runs
  /// sweep resolves every pending runner from that repo, so it costs ~one sweep per
  /// repo rather than one per row.
  func resolveRecentConclusions(limit: Int = 12) async {
    // `.inProgress` is also unresolved: GitHub can still be settling the job when
    // the ephemeral agent exits. Treating it as terminal left History stuck on
    // "Running" forever after one unlucky early lookup.
    conclusionResolutionGeneration += 1
    let generation = conclusionResolutionGeneration
    let authEpoch = authRequestEpoch
    let historyEpoch = historyRequestEpoch
    let unresolved = runHistory.prefix(limit).filter {
      $0.githubJobId == nil || $0.jobConclusion == nil || $0.jobConclusion == .inProgress
    }
    guard !unresolved.isEmpty else { return }
    for (repo, records) in Dictionary(grouping: unresolved, by: { $0.repo }) {
      guard !Task.isCancelled, authRequestEpoch == authEpoch,
        historyRequestEpoch == historyEpoch,
        conclusionResolutionGeneration == generation
      else { return }
      guard let client = client(forRepo: repo) else { continue }
      var undiscovered: [RunRecord] = []
      for record in records {
        guard let jobId = record.githubJobId else {
          undiscovered.append(record)
          continue
        }
        let job: WorkflowJob
        do {
          job = try await client.getJob(jobId: jobId, etagged: true)
        } catch {
          if Self.isCancellation(error) { return }
          continue
        }
        guard !Task.isCancelled, authRequestEpoch == authEpoch,
          historyRequestEpoch == historyEpoch,
          conclusionResolutionGeneration == generation
        else { return }
        updateRun(record.id, from: job)
      }
      guard !undiscovered.isEmpty,
        let jobs = await client.recentJobs(
          since: undiscovered.map(\.startedAt).min() ?? Date(),
          until: undiscovered.map(\.endedAt).max(), etagged: true)
      else { continue }
      guard !Task.isCancelled, authRequestEpoch == authEpoch,
        historyRequestEpoch == historyEpoch,
        conclusionResolutionGeneration == generation
      else { return }
      for record in undiscovered {
        guard let job = GitHubClient.pickJob(jobs, runnerName: record.id) else { continue }
        updateRun(record.id, from: job)
      }
    }
  }

  /// Split text into lines off the main actor (nonisolated async) so a large log
  /// never churns the main thread when it's stored/rendered.
  private nonisolated func splitLines(_ text: String) async -> [String] {
    text.isEmpty
      ? [] : text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
  }

  /// Look up the job a currently-online runner is executing (for the live step
  /// checklist). Re-callable on a poll; updates the cached entry in place.
  /// Poll GitHub for which of our runners are BUSY (executing a job) so the
  /// dashboard's activity ring spins only during a real job — not for an idle but
  /// online runner. Cheap: one ETagged `listRunners` per repo with visible runners.
  /// Driven by the Runners pane's `.task` while it's visible; clears itself offline.
  func refreshRunnerBusy() async {
    busyRefreshGeneration += 1
    let generation = busyRefreshGeneration
    let authEpoch = authRequestEpoch
    guard state == .online, TokenStore.load() != nil else {
      if !busyRunnerNames.isEmpty { busyRunnerNames = [] }
      return
    }
    var busy: Set<String> = []
    // Only repos with a visible runner need a busy-status dot. Polling every
    // scale-zero orchestrator every six seconds wasted quota while showing no UI.
    // `listRunners` is ETagged, so unchanged live fleets return quota-free 304s.
    let runnersByRepo = Dictionary(grouping: runners, by: \.repoFullName)
    for (repoName, localRunners) in runnersByRepo {
      guard !Task.isCancelled, authRequestEpoch == authEpoch,
        busyRefreshGeneration == generation, state == .online
      else { return }
      guard let client = client(forRepo: repoName) else { continue }
      do {
        let remote = try await client.listRunners()
        guard !Task.isCancelled, authRequestEpoch == authEpoch,
          busyRefreshGeneration == generation, state == .online
        else { return }
        for runner in remote where runner.busy { busy.insert(runner.name) }
      } catch {
        if Self.isCancellation(error) { return }
        // Preserve the last known verdict for this repo during a transient
        // failure; an outage must not make a genuinely busy runner look idle.
        let localNames = Set(localRunners.map { $0.runner.id })
        busy.formUnion(busyRunnerNames.intersection(localNames))
      }
    }
    busy.formIntersection(Set(runners.map { $0.runner.id }))
    // Skip the publish when the busy set is unchanged (the common case on a
    // steady fleet) — an unconditional write here fired objectWillChange every
    // 6s and relayout the whole window even when nothing moved.
    if busy != busyRunnerNames { busyRunnerNames = busy }
  }

  /// `busy` is GitHub's runner-API verdict for this runner (from `busyRunnerNames`):
  /// it decides whether an unmatched lookup reads as `.running` (busy → job just
  /// not indexed yet) or `.notFound` (idle ephemeral runner). When the jobs API
  /// itself reports an in-progress job, its step checklist remains authoritative
  /// even if the separate runner busy-state poll is briefly behind.
  func loadRunnerJob(
    for runnerName: String, repo: String, startedAt: Date, busy: Bool
  ) async {
    let generation = (runnerJobRequestGeneration[runnerName] ?? 0) + 1
    runnerJobRequestGeneration[runnerName] = generation
    let authEpoch = authRequestEpoch
    func isCurrent() -> Bool {
      !Task.isCancelled && authRequestEpoch == authEpoch
        && runnerJobRequestGeneration[runnerName] == generation
        && runners.contains { $0.runner.id == runnerName }
    }
    guard let client = client(forRepo: repo) else {
      if isCurrent() {
        runnerJobs[runnerName] = .error("Sign in to GitHub to see the running job's steps.")
      }
      return
    }
    if runnerJobs[runnerName] == nil { runnerJobs[runnerName] = .loading }

    // Once correlation found the stable job id, refresh that one job directly.
    // This is one ETagged request instead of re-listing recent runs and walking
    // their jobs on every 4-second tick.
    if case .found(let knownJob) = runnerJobs[runnerName] {
      do {
        let refreshed = try await client.getJob(jobId: knownJob.id, etagged: true)
        guard isCurrent() else { return }
        runnerJobs[runnerName] = .found(refreshed)
      } catch {
        if Self.isCancellation(error) || !isCurrent() { return }
        runnerJobs[runnerName] = .error(Self.actionsErrorMessage(error))
      }
      return
    }

    // Structured await: off-main (nonisolated async) + cancels when the runner is
    // deselected / the dashboard closes. findJob throws on an Actions-read failure
    // (e.g. missing scope) so we surface it instead of mislabeling it "no job".
    do {
      let job = try await client.findJob(
        runnerName: runnerName, since: startedAt, preferActive: true, etagged: true)
      guard isCurrent() else { return }
      // No job matched yet: if the runner API says it's busy, the job just isn't
      // indexed yet (`.running`, consistent with the spinning ring); otherwise the
      // ephemeral runner is genuinely idle (`.notFound`).
      runnerJobs[runnerName] = job.map(RunnerJobState.found) ?? (busy ? .running : .notFound)
    } catch {
      if Self.isCancellation(error) || !isCurrent() { return }
      runnerJobs[runnerName] = .error(Self.actionsErrorMessage(error))
    }
  }

  /// Coalesce a burst of orchestrator `notify()` callbacks into ONE `sync()` per
  /// main-actor turn. A single runner exit or reconcile pass fires `notify()`
  /// from ~15 sites, and an all-repos fleet (or a runner stuck relaunching every
  /// ~90s) turns that into a storm of `@Published` writes — each one invalidates
  /// the whole dashboard (one NSHostingView), and the relayout churn eventually
  /// wedges the virtualized runner/sidebar `List`s into a blank-frame state.
  /// Collapsing to one publish per turn keeps `sync()`'s diff-before-publish
  /// logic intact but removes the churn that blanks the UI.
  private var syncScheduled = false
  private func scheduleSync() {
    guard !syncScheduled else { return }
    syncScheduled = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.syncScheduled = false
      self.sync()
    }
  }

  private func sync() {
    // Only mirror the live runner list here. We deliberately do NOT re-stamp
    // orch.lastError onto statusMessage on every change — that clobbered the
    // status line and made a single transient error look permanent.
    var rows: [FleetRunnerRow] = []
    var demand: [String: Int] = [:]
    var pollFailing: Set<String> = []
    var waitingCapacity: Set<String> = []
    var launchFailures: [String: String] = [:]
    var launchPaused: [String: RunnerOS] = [:]
    for (key, orch) in orchestrators {
      let os = fleetOS[key] ?? .macOS
      // Map back to the bare repo via fleetRepo (the OS is conveyed by the row's
      // logo) — no fragile suffix parsing, so every OS groups under its repo.
      let repoName = fleetRepo[key] ?? key
      for runner in orch.runners {
        rows.append(FleetRunnerRow(os: os, repoFullName: repoName, runner: runner))
      }
      demand[repoName, default: 0] += orch.demand.queuedMatching
      if orch.demand.lastPollFailed { pollFailing.insert(repoName) }
      if orch.demand.waitingForCapacity { waitingCapacity.insert(repoName) }
      if orch.demand.launchPaused { launchPaused[repoName] = os }
      if orch.launchFailing, let error = orch.lastError {
        launchFailures[repoName] = error
      }
    }
    // Diff before publishing: orchestrators call `notify()` on nearly every
    // state transition, but the row set is usually unchanged between them — an
    // unconditional assignment would fire objectWillChange and relayout the
    // whole window each time (the other published values below are diffed too).
    var structureChanged = false
    let sorted = rows.sorted { $0.id < $1.id }
    if sorted != runners {
      runners = sorted
      structureChanged = true
    }
    // Runner names are unique per ephemeral registration. Once a row disappears,
    // its live job/checklist and request generation can never be useful again.
    let liveRunnerIDs = Set(sorted.map { $0.runner.id })
    let liveRunnerJobs = runnerJobs.filter { liveRunnerIDs.contains($0.key) }
    if liveRunnerJobs != runnerJobs { runnerJobs = liveRunnerJobs }
    runnerJobRequestGeneration = runnerJobRequestGeneration.filter {
      liveRunnerIDs.contains($0.key)
    }
    let liveBusy = busyRunnerNames.intersection(liveRunnerIDs)
    if liveBusy != busyRunnerNames { busyRunnerNames = liveBusy }
    if demand != repoQueuedJobs { repoQueuedJobs = demand }
    let watched = Set(fleetRepo.values)
    if watched != watchedRepos {
      watchedRepos = watched
      structureChanged = true
    }
    if pollFailing != repoPollFailing { repoPollFailing = pollFailing }
    if waitingCapacity != repoWaitingForCapacity { repoWaitingForCapacity = waitingCapacity }
    if launchFailures != repoLaunchFailure { repoLaunchFailure = launchFailures }
    if launchPaused != repoLaunchPaused { repoLaunchPaused = launchPaused }
    let pauses = launchGate?.pauses ?? []
    if pauses != launchPauses { launchPauses = pauses }
    // When the rows/repos backing the two virtualized Lists actually change,
    // nudge the dashboard to relayout (the render-recovery guard against a
    // blank-frame List — see DashboardWindowController). Posted only on a real
    // structural change, so a steady fleet costs nothing.
    if structureChanged {
      NotificationCenter.default.post(name: .mactionsFleetStructureChanged, object: nil)
    }
  }
}
