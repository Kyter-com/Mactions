import Foundation

/// What `container image inspect` says about the local runner image.
public struct LinuxImageDetails: Equatable, Sendable {
  /// The image index's digest, which changes with every image GitHub publishes.
  public let digest: String
  /// When the arm64 image was built. The runner inside is about as old, and
  /// GitHub stops accepting old runners.
  public let created: Date?

  public init(digest: String, created: Date?) {
    self.digest = digest
    self.created = created
  }

  /// `nil` when the output doesn't describe an image. `container` 1.0.0 puts the
  /// digest under `configuration.descriptor`, 0.12 under `index`.
  public init?(inspectOutput: String) {
    guard
      let entry = try? JSONDecoder().decode([Entry].self, from: Data(inspectOutput.utf8)).first,
      let digest = entry.configuration?.descriptor?.digest ?? entry.index?.digest,
      !digest.isEmpty
    else { return nil }
    let arm64 = entry.variants?.first { $0.config?.architecture == "arm64" }
    self.init(digest: digest, created: arm64?.config?.created.flatMap(Self.date(from:)))
  }

  private struct Entry: Decodable {
    struct Descriptor: Decodable { let digest: String? }
    struct Configuration: Decodable { let descriptor: Descriptor? }
    struct Variant: Decodable {
      struct Config: Decodable {
        let architecture: String?
        let created: String?
      }
      let config: Config?
    }
    let configuration: Configuration?
    let index: Descriptor?
    let variants: [Variant]?
  }

  /// `2026-12-16T14:53:49.091159286Z`: the nanoseconds are dropped, since the
  /// ISO 8601 parser doesn't take them.
  private static func date(from created: String) -> Date? {
    try? Date(String(created.prefix(19)) + "Z", strategy: .iso8601)
  }
}

/// One check for a newer runner image, and the clean-up after one replaced the
/// image that was there. Both block on `container`: call them off the main actor.
public enum LinuxImageUpdate {
  public enum Outcome: Equatable, Sendable {
    case upToDate
    case updated
    case failed(String)
  }

  /// The arm64 image was 382 MB on 2026-12-24, so two hours allow for a line of
  /// about 0.05 MB/s. When nothing changed the whole check takes about a second.
  public static let pullTimeout: TimeInterval = 2 * 60 * 60
  /// Deleting an unpacked image is a few GB of file removal.
  public static let cleanUpTimeout: TimeInterval = 5 * 60

  /// Pull the image's tag and report whether that brought a different image. A
  /// failed pull leaves the local image as it was.
  public static func run(
    cli: LinuxContainerCLI, image: String,
    pullTimeout: TimeInterval = LinuxImageUpdate.pullTimeout,
    commandTimeout: TimeInterval = LinuxContainerProvider.commandTimeout
  ) -> Outcome {
    let started = Date()
    let before = details(cli: cli, image: image, commandTimeout: commandTimeout)
    let outcome: Outcome
    var after = before
    do {
      let pull = try Shell.run(
        cli.executable, cli.pullArgs(image: image), timeout: pullTimeout)
      if pull.ok {
        after = details(cli: cli, image: image, commandTimeout: commandTimeout)
        if let before, let after, before.digest != after.digest {
          outcome = .updated
        } else {
          outcome = .upToDate
        }
      } else {
        outcome = .failed(reason(from: pull))
      }
    } catch {
      outcome = .failed(String(describing: error))
    }
    log(outcome, details: after, seconds: Date().timeIntervalSince(started))
    return outcome
  }

  /// The local image, or `nil` when it is missing or `container` can't say.
  public static func details(
    cli: LinuxContainerCLI, image: String,
    commandTimeout: TimeInterval = LinuxContainerProvider.commandTimeout
  ) -> LinuxImageDetails? {
    guard
      let inspect = try? Shell.run(
        cli.executable, cli.imageInspectArgs(image: image), timeout: commandTimeout),
      inspect.ok
    else { return nil }
    return LinuxImageDetails(inspectOutput: inspect.stdout)
  }

  /// Delete what replaced images left on disk. `container` keeps a replaced
  /// image's layers and its unpacked copy until something asks it to collect
  /// them: three old runner images held 4.6 GB on the Mac this was written on.
  /// Running containers are unaffected, since each one runs from its own clone
  /// of the unpacked image.
  public static func cleanUp(
    cli: LinuxContainerCLI, timeout: TimeInterval = LinuxImageUpdate.cleanUpTimeout
  ) {
    let result = try? Shell.run(cli.executable, cli.imageCleanUpArgs(), timeout: timeout)
    ControlPlaneLog.log(
      "linux.image.clean_up", ["status": result.map { String($0.status) } ?? "timed_out"])
  }

  /// The last thing `container` said, without its `Error: ` prefix. Its progress
  /// lines go to stderr too, so the first line is rarely the reason.
  static func reason(from pull: Shell.Result) -> String {
    let line =
      pull.stderr.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .last { !$0.isEmpty }
    guard let line else { return "`container image pull` exited \(pull.status)" }
    return line.hasPrefix("Error: ") ? String(line.dropFirst("Error: ".count)) : line
  }

  private static func log(_ outcome: Outcome, details: LinuxImageDetails?, seconds: TimeInterval) {
    var fields = ["seconds": String(format: "%.1f", seconds)]
    if let details {
      fields["digest"] = details.digest
      if let created = details.created { fields["created"] = created.formatted(.iso8601) }
    }
    switch outcome {
    case .upToDate: fields["outcome"] = "up_to_date"
    case .updated: fields["outcome"] = "updated"
    case .failed(let reason):
      fields["outcome"] = "failed"
      fields["error"] = reason
    }
    ControlPlaneLog.log("linux.image.check", fields)
  }
}

/// Keeps the Linux runner image current while Linux runners are armed: a check
/// when Mactions goes online, then about one a day.
///
/// Why: the runner agent is part of the image, and GitHub stops giving jobs to
/// old agents. The image used to be pulled once at setup and never again, so on
/// 2026-12-24 a Mac with runner 2.337.0, published in August, was a day away from
/// losing every Linux job, with a warning only in the jobs' annotations. The
/// macOS agent has refreshed itself at go-online all along (`RunnerInstaller`).
///
/// Nothing waits for a check. Runners keep launching from the image that is there,
/// the tag moves once the new one is complete, and the next launch uses it.
@MainActor
public final class LinuxImageRefresher {
  public struct Schedule: Equatable, Sendable {
    /// Counted while the Mac is awake, so a laptop checks less often than once a
    /// day. GitHub gives weeks of notice, and going online checks anyway.
    public var interval: TimeInterval
    /// After a check that failed: a Mac that went online before its network did
    /// shouldn't wait a day.
    public var retryInterval: TimeInterval
    /// Between an update and deleting the image it replaced, so a runner that was
    /// just starting from the old one has its own clone by then.
    public var cleanUpDelay: TimeInterval

    public init(
      interval: TimeInterval = 24 * 60 * 60, retryInterval: TimeInterval = 60 * 60,
      cleanUpDelay: TimeInterval = 60
    ) {
      self.interval = interval
      self.retryInterval = retryInterval
      self.cleanUpDelay = cleanUpDelay
    }

    public func delay(after outcome: LinuxImageUpdate.Outcome) -> TimeInterval {
      if case .failed = outcome { return retryInterval }
      return interval
    }
  }

  /// The slow work, supplied by the caller and run off the main actor.
  public struct Operations: Sendable {
    public let check: @Sendable () async -> LinuxImageUpdate.Outcome
    public let cleanUp: @Sendable () async -> Void

    public init(
      check: @escaping @Sendable () async -> LinuxImageUpdate.Outcome,
      cleanUp: @escaping @Sendable () async -> Void
    ) {
      self.check = check
      self.cleanUp = cleanUp
    }

    public init(cli: LinuxContainerCLI, image: String) {
      self.init(
        check: { await Task.detached { LinuxImageUpdate.run(cli: cli, image: image) }.value },
        cleanUp: { await Task.detached { LinuxImageUpdate.cleanUp(cli: cli) }.value })
    }
  }

  public struct LastCheck: Equatable, Sendable {
    public let date: Date
    public let outcome: LinuxImageUpdate.Outcome
  }

  public private(set) var lastCheck: LastCheck?
  public var isChecking: Bool { inFlight != nil }
  /// Called when a check starts or ends.
  public var onChange: (() -> Void)?

  private let schedule: Schedule
  /// The check that is running. It outlives `stop()`: a download is left to finish,
  /// and whoever asks next joins it instead of starting a second one.
  private var inFlight: Task<LinuxImageUpdate.Outcome, Never>?
  private var loop: Task<Void, Never>?
  private var wait: KickableWait?

  public init(schedule: Schedule = Schedule()) {
    self.schedule = schedule
  }

  /// Check now and then on schedule, until `stop()`.
  public func start(_ operations: Operations) {
    stop()
    let wait = KickableWait()
    self.wait = wait
    loop = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let outcome = await self.check(operations)
        guard !Task.isCancelled else { return }
        await wait.wait(seconds: self.schedule.delay(after: outcome))
      }
    }
  }

  public func stop() {
    loop?.cancel()
    loop = nil
    wait = nil
  }

  /// Check now instead of at the next scheduled time. `operations` is used when no
  /// schedule is running (online with Linux not armed).
  public func checkNow(_ operations: Operations) {
    guard !isChecking else { return }
    if let wait {
      wait.kick()
    } else {
      Task { await check(operations) }
    }
  }

  /// A pull done elsewhere (the offline setup in Settings) counts as a check.
  public func recordCheck(_ outcome: LinuxImageUpdate.Outcome) {
    lastCheck = LastCheck(date: Date(), outcome: outcome)
    onChange?()
  }

  @discardableResult
  private func check(_ operations: Operations) async -> LinuxImageUpdate.Outcome {
    if let inFlight { return await inFlight.value }
    let task = Task { await operations.check() }
    inFlight = task
    onChange?()
    let outcome = await task.value
    inFlight = nil
    recordCheck(outcome)
    if outcome == .updated {
      let delay = UInt64(max(0, schedule.cleanUpDelay) * 1_000_000_000)
      Task {
        try? await Task.sleep(nanoseconds: delay)
        await operations.cleanUp()
      }
    }
    return outcome
  }
}
