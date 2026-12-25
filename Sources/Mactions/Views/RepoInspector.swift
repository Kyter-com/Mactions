import AppKit
import MactionsCore
import SwiftUI

/// The per-`(repo, platform)` combo editor — the right-hand panel on the live
/// window, shown when a repo (not a live runner) is selected in the grid. The
/// platforms are picked with **logo tiles** (a brand mark in a box whose border
/// highlights when that platform is enabled for this repo — the box IS the
/// checkbox), and each enabled platform gets its own card: runner count +
/// the read-only workflow `runs-on` label set. Everything is
/// offline-gated, matching the rest of the app — you configure while offline,
/// then watch the fleet you configured.
struct RepoInspector: View {
  @EnvironmentObject private var app: AppState
  /// The selected repo's id (`owner/name`), or nil when nothing is selected.
  let repoID: String?

  /// The pending remove-repo confirmation — item-binding dialog (macOS 27
  /// pattern): the item IS the repo to remove, so the destructive action can
  /// never run against a stale selection.
  @State private var pendingRemoveRepo: String?

  private var repoPlan: RepoPlan? {
    guard let repoID else { return nil }
    return app.plan.repos.first { $0.id == repoID }
  }

  var body: some View {
    Group {
      if let repoPlan {
        content(repoPlan)
      } else {
        DashboardEmptyState(
          systemImage: "slider.horizontal.3", title: "No repo selected",
          message: "Select a repository in the list to configure its platforms and runner count.")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  @ViewBuilder
  private func content(_ repoPlan: RepoPlan) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: MactionsTheme.Spacing.section) {
        header(repoPlan)

        // Runners for this repo repeatedly dying during launch (dead container
        // daemon, broken base image): the badge says "failing to launch"; the
        // actual error is only useful HERE, where the user is looking at the
        // repo. Without this, the failure loop is invisible diagnostically.
        if let launchError = app.repoLaunchFailure[repoPlan.repo.fullName] {
          Banner(launchError, severity: .warning, icon: "exclamationmark.triangle")
        }

        VStack(alignment: .leading, spacing: MactionsTheme.Spacing.tight) {
          SectionHeader("Platforms")
          HStack(spacing: MactionsTheme.Spacing.control) {
            osTile(.macOS, repoPlan: repoPlan)
            osTile(.windows, repoPlan: repoPlan)
            osTile(.linux, repoPlan: repoPlan)
            Spacer(minLength: 0)
          }
        }

        let enabled = repoPlan.enabledPlatforms
        if enabled.isEmpty {
          Banner(
            "No platforms enabled — tap a platform above to add a runner for this repo.",
            severity: .info)
        } else {
          ForEach(enabled) { os in
            platformDetail(repoPlan, os: os)
          }
        }
        // Edits are allowed while the fleet is live and staged until restart; the
        // dashboard's global "restart to apply" bar carries the message + action,
        // so we don't duplicate it here.
      }
      .padding(MactionsTheme.Spacing.section)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func header(_ repoPlan: RepoPlan) -> some View {
    HStack(spacing: MactionsTheme.Spacing.control) {
      VStack(alignment: .leading, spacing: 1) {
        Text(app.plan.isAllRepos ? "REPOSITORY OVERRIDE" : "CONFIGURE").eyebrow()
        Text(repoPlan.repo.name).font(.headline).lineLimit(1).truncationMode(.middle)
        Text(repoPlan.repo.owner).font(.caption).foregroundStyle(.secondary)
          .lineLimit(1).truncationMode(.middle)
      }
      Spacer(minLength: 0)
      Button(role: .destructive) {
        // Key the dialog on the repo ID, not the display name — the macOS 27
        // item-binding payload IS the thing the action consumes.
        pendingRemoveRepo = repoPlan.id
      } label: {
        Image(systemName: "trash")
      }
      .buttonStyle(.borderless)
      .controlSize(.small)
      .disabled(app.state != .offline)
      .help(app.state == .offline ? "Remove this repository" : MactionsTheme.Copy.offlineToManageRepos)
      .accessibilityLabel("Remove repository")
      .confirmationDialog(
        "Remove \(pendingRemoveRepo ?? repoPlan.id)?", item: $pendingRemoveRepo,
        titleVisibility: .visible
      ) { repoID in
        Button("Remove", role: .destructive) { app.removeRepo(id: repoID) }
        Button("Cancel", role: .cancel) {}
      } message: { _ in
        Text("This repository and all of its platform configuration will be removed.")
      }
    }
  }

  // MARK: Platform tiles (logo box + highlight = enabled for this repo)

  /// One platform tile. The accent border + fill ("selected") means the platform
  /// is enabled for THIS repo AND its image is ready — a persisted-but-unready
  /// combo shows the download badge instead of a contradictory highlight. Tapping
  /// a ready tile toggles it (offline only); an unready Windows/Linux tile opens
  /// the relevant Settings tab to build/pull its image.
  private func osTile(_ os: RunnerOS, repoPlan: RepoPlan) -> some View {
    let enabled = repoPlan.config(for: os)?.enabled ?? false
    let ready = isReady(os)
    let building = (os == .windows && app.windowsSetupBusy) || (os == .linux && app.linuxSetupBusy)
    let needsSetup = !ready && !building
    let selected = enabled && ready
    // Locked while this platform's image is building (the tap would fight the
    // build) OR during a go-online/offline transition (so an edit can't race the
    // plan snapshot mid-restart). Toggling is allowed in the stable online state —
    // it stages a pending restart. A locked tile dims so it reads as busy.
    let locked = building || app.isTransitioning
    return Button {
      handleTileTap(os, repoID: repoPlan.id, enabled: enabled, ready: ready)
    } label: {
      VStack(spacing: 5) {
        ZStack {
          // SAME white (adaptive .primary) for all three marks — needs-setup dims
          // via OPACITY only, never a different gray hue, so the set stays uniform.
          OSLogo(os: os, size: 26, tint: .primary)
            .opacity(building ? 0 : (needsSetup ? 0.5 : 1))
          if building { ProgressView().controlSize(.small) }
        }
        .frame(width: 66, height: 52)
        .background(
          RoundedRectangle(cornerRadius: MactionsTheme.Radius.inner)
            .fill(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08)))
        .overlay(
          RoundedRectangle(cornerRadius: MactionsTheme.Radius.inner)
            .strokeBorder(
              selected ? Color.accentColor : Color.secondary.opacity(0.18),
              lineWidth: selected ? 2 : 1)
        )
        // A download badge (needs-setup) or a check (selected) sits OUTSIDE the
        // box so it never crowds the logo.
        .overlay(alignment: .topTrailing) {
          if needsSetup {
            Image(systemName: "arrow.down.circle.fill")
              .font(.system(size: 13))
              .foregroundStyle(Color.accentColor, Color(NSColor.windowBackgroundColor))
              .offset(x: 5, y: -5)
          } else if selected {
            Image(systemName: "checkmark.circle.fill")
              .font(.system(size: 13))
              .foregroundStyle(Color.white, Color.accentColor)
              .offset(x: 5, y: -5)
          }
        }
        Text(os.displayName)
          .font(.caption2.weight(selected ? .semibold : .regular))
          .foregroundStyle(selected ? .primary : .secondary)
          .lineLimit(1)
      }
      .contentShape(Rectangle())
      .opacity(locked ? 0.5 : 1)
    }
    .buttonStyle(.plain)
    .disabled(locked)
    .help(tileHelp(os, ready: ready, enabled: enabled))
    // The tile is an image-only control; spell out which OS and its state for
    // VoiceOver (otherwise just "button, image").
    .accessibilityLabel(os.displayName)
    .accessibilityValue(enabled ? "enabled" : (needsSetup ? "needs setup" : "off"))
    .accessibilityHint(tileHelp(os, ready: ready, enabled: enabled))
  }

  private func handleTileTap(_ os: RunnerOS, repoID: String, enabled: Bool, ready: Bool) {
    if ready {
      app.setPlatform(os, enabled: !enabled, repoID: repoID)
    } else {
      // Not set up yet → jump to the Settings tab that builds/pulls its image.
      app.presentSettings(os == .linux ? .linux : .windows)
    }
  }

  private func tileHelp(_ os: RunnerOS, ready: Bool, enabled: Bool) -> String {
    switch os {
    case .macOS:
      return enabled
        ? "macOS runners enabled — tap to disable."
        : "Run a macOS runner fleet (a local process per job)."
    case .windows:
      if !ready { return "Windows needs a one-time base image — opens Settings → Windows to build it." }
      return enabled ? "Windows enabled — tap to disable." : "Enable a throwaway Win11-ARM VM per job."
    case .linux:
      if !ready { return app.linuxAvailabilityNotice ?? "Linux needs setup — opens Settings → Linux." }
      return enabled ? "Linux enabled — tap to disable." : "Enable a throwaway arm64 container per job."
    }
  }

  // MARK: One enabled platform's config card

  @ViewBuilder
  private func platformDetail(_ repoPlan: RepoPlan, os: RunnerOS) -> some View {
    let config = repoPlan.config(for: os)
    let ready = isReady(os)
    Card {
      HStack(spacing: MactionsTheme.Spacing.tight) {
        OSLogo(os: os, size: 15).frame(width: 18)
        Text(os.displayName).font(.callout.weight(.semibold))
        Spacer(minLength: 0)
      }

      if !ready {
        let setupMessage =
          os == .linux
          ? (app.linuxAvailabilityNotice
            ?? "Linux isn't ready on this Mac — open Settings → Linux to repair setup.")
          : "\(os.displayName) isn't set up on this Mac — open Settings → \(os.displayName) to "
            + "\(os == .windows ? "build the base image" : "pull the runner image")."
        Banner(
          setupMessage,
          severity: .warning, icon: "wrench.and.screwdriver")
      }

      let defaultCount = app.defaultCount(for: os)
      Stepper(
        "Max runners: \(config?.count ?? defaultCount)",
        value: countBinding(repoID: repoPlan.id, os: os), in: 1...5)
        .disabled(app.isTransitioning)
      // Scale-from-zero: the count is a CEILING, not a warm pool — runners
      // start when matching jobs queue and retire when the queue empties.
      Text(
        os == .macOS
          ? "Runners start on demand when jobs queue — up to this many at once, further capped "
            + "by this Mac's RAM/CPU and free disk."
          : "Runners start on demand when jobs queue — up to this many throwaway "
            + "\(os == .windows ? "VMs" : "containers") at once, further capped by "
            + "this Mac's \(os == .windows ? "RAM" : "RAM/CPU").")
        .font(.caption).foregroundStyle(.secondary)

      if os == .linux {
        linuxExtras(repoPlan)
      }

      VStack(alignment: .leading, spacing: MactionsTheme.Spacing.tight) {
        WorkflowRunsOnLabels(labels: labels(for: repoPlan, os: os))
      }
    }
  }

  /// A repository's opt-in Linux extras. Each adds a `runs-on` label (shown below),
  /// so a workflow that needs one asks for it and waits for a runner that has it.
  @ViewBuilder
  private func linuxExtras(_ repoPlan: RepoPlan) -> some View {
    let options = repoPlan.config(for: .linux)?.linuxOptions ?? LinuxRunnerOptions()
    Toggle("Docker", isOn: dockerBinding(repoID: repoPlan.id))
      .toggleStyle(.switch)
      .controlSize(.small)
      .disabled(app.isTransitioning)
    Text(
      "Starts a Docker daemon in each job's VM, so docker commands, service containers and "
        + "job containers work. The VM gets every Linux capability: turn it on only for "
        + "repositories you trust."
    )
    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    Toggle("x86-64 programs (Rosetta)", isOn: rosettaBinding(repoID: repoPlan.id))
      .toggleStyle(.switch)
      .controlSize(.small)
      .disabled(app.isTransitioning)
    Text(
      "Runs x86-64 Linux programs through Rosetta, including linux/amd64 Docker images and "
        + "builds when Docker is on. Slower than arm64; the runner itself stays arm64."
    )
    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    if options.rosetta && !app.rosettaInstalled {
      Banner(
        "Rosetta isn't installed on this Mac, so these runners start without it. "
          + "Install it with: softwareupdate --install-rosetta",
        severity: .warning, icon: "exclamationmark.triangle")
    }
  }

  // MARK: Readiness

  private func isReady(_ os: RunnerOS) -> Bool {
    switch os {
    case .macOS: return true
    case .windows: return app.windowsImageReady
    case .linux: return app.linuxRunnerUsable
    }
  }

  // MARK: Bindings (each write goes through the offline-gated AppState mutators)

  private func countBinding(repoID: String, os: RunnerOS) -> Binding<Int> {
    let fallback = app.defaultCount(for: os)
    return Binding(
      get: {
        app.plan.repos.first { $0.id == repoID }?.config(for: os)?.count ?? fallback
      },
      set: { app.setCount($0, os: os, repoID: repoID) })
  }

  private func dockerBinding(repoID: String) -> Binding<Bool> {
    Binding(
      get: { linuxOptions(repoID: repoID).docker },
      set: {
        var options = linuxOptions(repoID: repoID)
        options.docker = $0
        app.setLinuxOptions(options, repoID: repoID)
      })
  }

  private func rosettaBinding(repoID: String) -> Binding<Bool> {
    Binding(
      get: { linuxOptions(repoID: repoID).rosetta },
      set: {
        var options = linuxOptions(repoID: repoID)
        options.rosetta = $0
        app.setLinuxOptions(options, repoID: repoID)
      })
  }

  private func linuxOptions(repoID: String) -> LinuxRunnerOptions {
    app.plan.repos.first { $0.id == repoID }?.config(for: .linux)?.linuxOptions
      ?? LinuxRunnerOptions()
  }

  /// The labels this combo's runners register with, extras included.
  private func labels(for repoPlan: RepoPlan, os: RunnerOS) -> [String] {
    repoPlan.config(for: os)?.runnerLabels(for: os, rosettaInstalled: app.rosettaInstalled)
      ?? os.defaultLabels
  }
}

// MARK: - All Repositories Defaults

/// The root configuration surface for all-repos discovery. Explicit repository
/// rows remain in the selector as overrides; discovered repos use these defaults
/// until they are added explicitly.
struct AllRepositoriesInspector: View {
  @EnvironmentObject private var app: AppState

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: MactionsTheme.Spacing.section) {
        header
        Banner(
          "Named repositories are overrides. Other admin repos use these defaults when queued jobs appear.",
          severity: .info, icon: "antenna.radiowaves.left.and.right")

        VStack(alignment: .leading, spacing: MactionsTheme.Spacing.tight) {
          SectionHeader("Default Platforms")
          ForEach(RunnerOS.allCases) { os in
            defaultPlatformCard(os)
          }
        }

        VStack(alignment: .leading, spacing: MactionsTheme.Spacing.tight) {
          SectionHeader("Host Capacity")
          Card {
            InfoRow("macOS runners", value: macOSCapacityText, systemImage: "desktopcomputer")
            InfoRow("Windows VMs", value: windowsCapacityText, systemImage: "memorychip")
            InfoRow("Linux containers", value: linuxCapacityText, systemImage: "cpu")
          }
        }
      }
      .padding(MactionsTheme.Spacing.section)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var header: some View {
    HStack(spacing: MactionsTheme.Spacing.control) {
      VStack(alignment: .leading, spacing: 1) {
        Text("DEFAULTS").eyebrow()
        Text("All repositories").font(.headline)
        Text(defaultSummary).font(.caption).foregroundStyle(.secondary)
          .lineLimit(1).truncationMode(.tail)
      }
      Spacer(minLength: 0)
      Toggle(
        "Watch all",
        isOn: Binding(get: { app.plan.isAllRepos }, set: { app.setAllRepos($0) }))
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
        .disabled(app.isTransitioning)
        .help("Watch all repositories you can administer")
    }
  }

  private var defaultSummary: String {
    let parts = RunnerOS.allCases.compactMap { os -> String? in
      guard app.isDefaultPlatform(os) else { return nil }
      let count = app.defaultCount(for: os)
      return count > 1 ? "\(os.displayName) ×\(count)" : os.displayName
    }
    return parts.isEmpty ? "No default platforms" : parts.joined(separator: " · ")
  }

  private func defaultPlatformCard(_ os: RunnerOS) -> some View {
    let enabled = app.isDefaultPlatform(os)
    let ready = isReady(os)
    return Card {
      HStack(spacing: MactionsTheme.Spacing.tight) {
        OSLogo(os: os, size: 15).frame(width: 18)
        Text(os.displayName).font(.callout.weight(.semibold))
        Spacer(minLength: 0)
        Toggle(
          os.displayName,
          isOn: Binding(get: { app.isDefaultPlatform(os) }, set: { app.setDefaultPlatform(os, on: $0) }))
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.small)
          .disabled(app.isTransitioning)
      }

      if enabled {
        Stepper(
          "Max runners per repo: \(app.defaultCount(for: os))",
          value: Binding(get: { app.defaultCount(for: os) }, set: { app.setDefaultCount($0, os: os) }),
          in: 1...5)
          .disabled(app.isTransitioning)
        Text(defaultCountHelp(for: os))
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        WorkflowRunsOnLabels(labels: os.defaultLabels)
        if !ready {
          setupBanner(for: os)
        }
      } else {
        Text("Off for discovered repositories.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private func defaultCountHelp(for os: RunnerOS) -> String {
    switch os {
    case .macOS:
      return "Each discovered repo can request this many macOS jobs; \(macOSCapacitySentence)."
    case .windows:
      return "Each discovered repo can request this many Windows jobs; \(windowsCapacitySentence)."
    case .linux:
      return "Each discovered repo can request this many Linux jobs; \(linuxCapacitySentence)."
    }
  }

  @ViewBuilder
  private func setupBanner(for os: RunnerOS) -> some View {
    switch os {
    case .macOS:
      EmptyView()
    case .windows:
      Banner(
        "Windows defaults are enabled, but the Windows base image is not ready.",
        severity: .warning, icon: "wrench.and.screwdriver"
      ) {
        Button("Open Windows Settings") { app.presentSettings(.windows) }
          .controlSize(.small)
      }
    case .linux:
      Banner(
        app.linuxAvailabilityNotice
          ?? "Linux defaults are enabled, but Linux setup is not ready.",
        severity: .warning, icon: "wrench.and.screwdriver"
      ) {
        Button("Open Linux Settings") { app.presentSettings(.linux) }
          .controlSize(.small)
      }
    }
  }

  private func isReady(_ os: RunnerOS) -> Bool {
    switch os {
    case .macOS: return true
    case .windows: return app.windowsImageReady
    case .linux: return app.linuxRunnerUsable
    }
  }

  private var windowsCapacityText: String {
    let max = app.capacity.windowsMaxConcurrentVMs
    return max == 0 ? "0" : "\(max)"
  }

  private var macOSCapacityText: String {
    let max = app.capacity.macOSMaxConcurrentRunners
    return max == 0 ? "0" : "\(max) soft"
  }

  private var linuxCapacityText: String {
    let max = app.capacity.linuxMaxConcurrentContainers
    return max == 0 ? "0" : "\(max)"
  }

  private var windowsCapacitySentence: String {
    let max = app.capacity.windowsMaxConcurrentVMs
    return max == 0
      ? "no Windows VMs can run until setup or RAM budget is available"
      : "this Mac can run \(max) Windows VM\(max == 1 ? "" : "s") host-wide"
  }

  private var macOSCapacitySentence: String {
    let budget = app.macOSBudget
    if budget.hardwareMaxConcurrentRunners == 0 {
      return "this Mac's \(budget.limitedBy == .cpu ? "CPU" : "RAM") can't safely run a macOS job"
    }
    let freeGB = budget.availableStorageGB ?? 0
    let max = budget.maxConcurrentRunners
    if max == 0 {
      return "none can start until \(budget.storageGBForNextRunner) GB of disk is free "
        + "(\(freeGB) GB now)"
    }
    let admits = "this Mac can admit \(max) macOS runner\(max == 1 ? "" : "s") host-wide"
    return budget.limitedBy == .storage ? "\(admits), limited by free disk (\(freeGB) GB)" : admits
  }

  private var linuxCapacitySentence: String {
    let max = app.capacity.linuxMaxConcurrentContainers
    return max == 0
      ? "no Linux containers can run until setup or capacity is available"
      : "this Mac can run \(max) Linux container\(max == 1 ? "" : "s") host-wide"
  }
}
