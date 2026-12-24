import XCTest

@testable import MactionsCore

/// The Linux runner image is checked at go-online and once a day (see
/// `LinuxImageRefresher` for why). A fake `container` script stands in for the
/// CLI: `image inspect` prints the image that is "there", and `image pull` can
/// replace it. The check against the real runtime is `testLiveImageCheck`, which
/// runs when `MACTIONS_LIVE_LINUX_IMAGE=1`.
final class LinuxImageUpdateTests: XCTestCase {
  // MARK: What `container image inspect` says

  func testReadsTheImageFromContainer1InspectOutput() throws {
    // Shape recorded from container 1.0.0 on 2026-12-24, cut to what is read.
    let details = try XCTUnwrap(
      LinuxImageDetails(
        inspectOutput: """
          [{"configuration": {"creationDate": "2026-12-16T14:52:55Z",
              "descriptor": {"digest": "sha256:c42d", "size": 1609}, "name": "img:latest"},
            "id": "c42d",
            "variants": [
              {"config": {"architecture": "amd64", "created": "2026-12-15T01:02:03.455Z"},
               "digest": "sha256:f27b", "size": 451398495},
              {"config": {"architecture": "arm64", "created": "2026-12-16T14:53:49.091159286Z"},
               "digest": "sha256:9875", "size": 382436550}]}]
          """))
    XCTAssertEqual(details.digest, "sha256:c42d")
    XCTAssertEqual(
      details.created, try Date("2026-12-16T14:53:49Z", strategy: .iso8601),
      "the arm64 image's date: that is the one runners use")
  }

  func testReadsTheImageFromContainer012InspectOutput() throws {
    let details = try XCTUnwrap(
      LinuxImageDetails(
        inspectOutput: """
          [{"name": "img:latest", "index": {"digest": "sha256:e549", "size": 1609},
            "variants": [{"platform": {"architecture": "arm64", "os": "linux"}, "size": 1,
              "config": {"architecture": "arm64", "created": "2026-08-27T00:22:14Z"}}]}]
          """))
    XCTAssertEqual(details.digest, "sha256:e549")
    XCTAssertEqual(details.created, try Date("2026-08-27T00:22:14Z", strategy: .iso8601))
  }

  func testOutputThatIsNotAnInspectedImageReadsAsNothing() {
    for output in ["", "[]", "{}", "Error: not found", #"[{"configuration": {}}]"#] {
      XCTAssertNil(LinuxImageDetails(inspectOutput: output), output)
    }
  }

  // MARK: One check

  func testACheckThatChangesNothingIsUpToDate() throws {
    let fake = try FakeImageCLI(pullBody: "exit 0")
    XCTAssertEqual(LinuxImageUpdate.run(cli: fake.cli, image: "img:latest"), .upToDate)
    XCTAssertEqual(
      fake.calls(),
      [
        "image inspect img:latest", "image pull --platform linux/arm64 img:latest",
        "image inspect img:latest",
      ])
  }

  func testACheckThatBringsAnotherImageIsAnUpdate() throws {
    let fake = try FakeImageCLI(pullBody: "echo sha256:new > \"$digest\"")
    XCTAssertEqual(LinuxImageUpdate.run(cli: fake.cli, image: "img:latest"), .updated)
  }

  func testAFailedPullSaysWhatContainerSaidLast() throws {
    // `container` writes its progress to stderr too, ahead of the reason.
    let fake = try FakeImageCLI(
      pullBody: "echo '[1/2] Fetching image [0s]' >&2; echo 'Error: no route to host' >&2; exit 1")
    XCTAssertEqual(
      LinuxImageUpdate.run(cli: fake.cli, image: "img:latest"), .failed("no route to host"))
  }

  func testAFailedPullThatSaysNothingStillHasAReason() throws {
    let fake = try FakeImageCLI(pullBody: "exit 3")
    XCTAssertEqual(
      LinuxImageUpdate.run(cli: fake.cli, image: "img:latest"),
      .failed("`container image pull` exited 3"))
  }

  func testAPullThatHangsIsStopped() throws {
    let fake = try FakeImageCLI(pullBody: "sleep 30")
    let started = Date()
    let outcome = LinuxImageUpdate.run(cli: fake.cli, image: "img:latest", pullTimeout: 0.3)
    guard case .failed = outcome else { return XCTFail("\(outcome)") }
    XCTAssertLessThan(Date().timeIntervalSince(started), 10)
  }

  func testAnImageThatCannotBeReadIsNeverReportedAsUpdated() throws {
    // Without the digest from before there is nothing to compare with, and an
    // "update" would claim something nobody saw.
    let fake = try FakeImageCLI(pullBody: "echo sha256:new > \"$digest\"")
    try fake.setDigest(nil)
    XCTAssertEqual(LinuxImageUpdate.run(cli: fake.cli, image: "img:latest"), .upToDate)
  }

  func testACLIThatCannotRunIsAFailedCheck() {
    let outcome = LinuxImageUpdate.run(
      cli: ContainerCLI(executable: "/nonexistent/container"), image: "img:latest")
    guard case .failed = outcome else { return XCTFail("\(outcome)") }
  }

  // MARK: Clean-up

  func testCleanUpOnlyCollectsWhatNoImageRefersTo() throws {
    let fake = try FakeImageCLI(pullBody: "exit 0")
    LinuxImageUpdate.cleanUp(cli: fake.cli)
    XCTAssertEqual(
      fake.calls(), ["image delete --force mactions.invalid/replaced-runner-image:none"],
      "`image prune` would also delete images the user pulled by digest, and a real name "
        + "would delete that image")
  }

  // MARK: Which images update themselves

  func testOnlyTheOfficialLatestImageUpdatesItself() {
    XCTAssertTrue(LinuxRunnerImage.updatesItself("ghcr.io/actions/actions-runner:latest"))
    XCTAssertFalse(
      LinuxRunnerImage.updatesItself("ghcr.io/actions/actions-runner:2.339.1"), "pinned on purpose")
    XCTAssertFalse(LinuxRunnerImage.updatesItself("my-runner:latest"), "may exist only on this Mac")
  }

  // MARK: Live

  /// Checks the real runner image once and prints what was found:
  /// `MACTIONS_LIVE_LINUX_IMAGE=1 swift test --filter testLiveImageCheck`.
  /// Downloads a new image if there is one. Deletes nothing.
  func testLiveImageCheck() throws {
    guard ProcessInfo.processInfo.environment["MACTIONS_LIVE_LINUX_IMAGE"] == "1" else {
      throw XCTSkip("set MACTIONS_LIVE_LINUX_IMAGE=1 to check the real runner image")
    }
    let cli = try XCTUnwrap(LinuxContainerProviderFactory.detectInstalledCLI())
    let image = LinuxRunnerImage.imageRef()
    let started = Date()
    let outcome = LinuxImageUpdate.run(cli: cli, image: image)
    let details = try XCTUnwrap(LinuxImageUpdate.details(cli: cli, image: image))
    print("outcome \(outcome) in \(Date().timeIntervalSince(started)) s, \(details)")
    XCTAssertTrue([.upToDate, .updated].contains(outcome), "\(outcome)")
    XCTAssertNotNil(details.created)
  }
}

/// When checks run: at go-online, daily, sooner after a failure, on request, and
/// never two at once.
@MainActor
final class LinuxImageRefresherTests: XCTestCase {
  func testChecksAtOnceAndThenOnSchedule() async {
    let work = FakeWork()
    let refresher = LinuxImageRefresher(schedule: .init(interval: 0.05, retryInterval: 60))
    refresher.start(work.operations)
    defer { refresher.stop() }
    await eventually { await work.checks >= 3 }
  }

  func testAFailedCheckIsRepeatedSoonerThanTheNextScheduledOne() async {
    let work = FakeWork(outcomes: [.failed("offline"), .failed("offline"), .upToDate])
    let refresher = LinuxImageRefresher(schedule: .init(interval: 60, retryInterval: 0.05))
    refresher.start(work.operations)
    defer { refresher.stop() }
    await eventually { await work.checks == 3 }
    try? await Task.sleep(nanoseconds: 300_000_000)  // six retry intervals
    let checks = await work.checks
    XCTAssertEqual(checks, 3, "a check that worked waits for the next scheduled one")
  }

  func testTheDefaultScheduleIsDailyAndRetriesWithinTheHour() {
    let schedule = LinuxImageRefresher.Schedule()
    XCTAssertEqual(schedule.delay(after: .upToDate), 24 * 60 * 60)
    XCTAssertEqual(schedule.delay(after: .updated), 24 * 60 * 60)
    XCTAssertEqual(schedule.delay(after: .failed("offline")), 60 * 60)
  }

  func testCheckNowCutsTheWaitShort() async {
    let work = FakeWork()
    let refresher = LinuxImageRefresher(schedule: .init(interval: 60, retryInterval: 60))
    refresher.start(work.operations)
    defer { refresher.stop() }
    await eventually { await work.checks == 1 && !refresher.isChecking }
    refresher.checkNow(work.operations)
    await eventually { await work.checks == 2 }
  }

  func testCheckNowWorksWithoutASchedule() async {
    // Online with Linux not armed: the button still checks, once.
    let work = FakeWork()
    let refresher = LinuxImageRefresher(schedule: .init(interval: 0.05, retryInterval: 0.05))
    refresher.checkNow(work.operations)
    await eventually { refresher.lastCheck != nil }
    try? await Task.sleep(nanoseconds: 300_000_000)
    let checks = await work.checks
    XCTAssertEqual(checks, 1)
  }

  func testARequestDuringACheckDoesNotStartOrQueueAnother() async {
    let work = FakeWork(held: true)
    let refresher = LinuxImageRefresher(schedule: .init(interval: 60, retryInterval: 60))
    refresher.start(work.operations)
    defer { refresher.stop() }
    await eventually { await work.checks == 1 }
    refresher.checkNow(work.operations)
    await work.release()
    await eventually { !refresher.isChecking }
    try? await Task.sleep(nanoseconds: 200_000_000)
    let checks = await work.checks
    XCTAssertEqual(checks, 1)
  }

  func testStopEndsTheSchedule() async {
    let work = FakeWork()
    let refresher = LinuxImageRefresher(schedule: .init(interval: 0.05, retryInterval: 0.05))
    refresher.start(work.operations)
    await eventually { await work.checks >= 2 }
    refresher.stop()
    try? await Task.sleep(nanoseconds: 100_000_000)  // a check already running may end
    let stopped = await work.checks
    try? await Task.sleep(nanoseconds: 300_000_000)
    let later = await work.checks
    XCTAssertEqual(later, stopped)
  }

  func testGoingBackOnlineJoinsADownloadThatIsStillRunning() async {
    let work = FakeWork(held: true)
    let refresher = LinuxImageRefresher(schedule: .init(interval: 60, retryInterval: 60))
    refresher.start(work.operations)
    await eventually { await work.checks == 1 }
    refresher.stop()
    XCTAssertTrue(refresher.isChecking, "a download is left to finish")
    refresher.start(work.operations)
    defer { refresher.stop() }
    try? await Task.sleep(nanoseconds: 100_000_000)
    let during = await work.checks
    XCTAssertEqual(during, 1, "two pulls of one image would compete for the line")
    await work.release()
    await eventually { refresher.lastCheck?.outcome == .upToDate && !refresher.isChecking }
  }

  func testOnlyAnUpdateIsFollowedByCleanUp() async {
    let work = FakeWork(outcomes: [.upToDate, .failed("offline"), .updated, .upToDate])
    let refresher = LinuxImageRefresher(
      schedule: .init(interval: 0.05, retryInterval: 0.05, cleanUpDelay: 0.05))
    refresher.start(work.operations)
    await eventually { await work.cleanUps >= 1 }
    refresher.stop()
    try? await Task.sleep(nanoseconds: 300_000_000)
    let cleanUps = await work.cleanUps
    let checksBefore = await work.checksBeforeFirstCleanUp
    XCTAssertEqual(cleanUps, 1)
    XCTAssertGreaterThanOrEqual(checksBefore, 3, "nothing is deleted before an image was replaced")
  }

  func testReportsWhenACheckStartsAndHowItEnded() async {
    let work = FakeWork(outcomes: [.failed("offline")], held: true)
    let refresher = LinuxImageRefresher(schedule: .init(interval: 60, retryInterval: 60))
    var seen: [Bool] = []
    refresher.onChange = { seen.append(refresher.isChecking) }
    defer { refresher.onChange = nil }
    XCTAssertNil(refresher.lastCheck)
    refresher.checkNow(work.operations)
    await eventually { await work.checks == 1 }
    await work.release()
    await eventually { refresher.lastCheck?.outcome == .failed("offline") }
    XCTAssertEqual(seen, [true, false])
  }

  private func eventually(
    _ condition: @MainActor () async -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
      if await condition() { return }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("condition not met within 5 s", file: file, line: line)
  }
}

/// Counts checks and clean-ups, answers with `outcomes` in order (the last one
/// repeats), and with `held` keeps every check running until `release()`.
private actor FakeWork {
  private(set) var checks = 0
  private(set) var cleanUps = 0
  private(set) var checksBeforeFirstCleanUp = 0
  private var outcomes: [LinuxImageUpdate.Outcome]
  private var held: Bool

  init(outcomes: [LinuxImageUpdate.Outcome] = [.upToDate], held: Bool = false) {
    self.outcomes = outcomes
    self.held = held
  }

  func release() { held = false }

  nonisolated var operations: LinuxImageRefresher.Operations {
    .init(check: { await self.check() }, cleanUp: { await self.cleanUp() })
  }

  private func check() async -> LinuxImageUpdate.Outcome {
    checks += 1
    let outcome = outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
    while held { try? await Task.sleep(nanoseconds: 5_000_000) }
    return outcome
  }

  private func cleanUp() {
    if cleanUps == 0 { checksBeforeFirstCleanUp = checks }
    cleanUps += 1
  }
}

/// A `container` stand-in: records its arguments, prints an inspected image with
/// the digest in `$digest`, and runs `pullBody` for a pull.
private final class FakeImageCLI {
  let cli: ContainerCLI
  private let directory: URL

  init(pullBody: String) throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("mactions-image-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let script = directory.appendingPathComponent("container")
    cli = ContainerCLI(executable: script.path)
    try """
      #!/bin/bash
      calls='\(directory.path)/calls'
      digest='\(directory.path)/digest'
      echo "$*" >> "$calls"
      case "$1 $2" in
        "image inspect")
          [ -s "$digest" ] || { echo 'Error: not found' >&2; exit 1; }
          echo "[{\\"configuration\\":{\\"descriptor\\":{\\"digest\\":\\"$(cat "$digest")\\"}}}]" ;;
        "image pull")
          \(pullBody) ;;
      esac
      """.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    try setDigest("sha256:old")
  }

  deinit { try? FileManager.default.removeItem(at: directory) }

  func setDigest(_ digest: String?) throws {
    try (digest ?? "").write(
      to: directory.appendingPathComponent("digest"), atomically: true, encoding: .utf8)
  }

  func calls() -> [String] {
    let text =
      (try? String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
    return text.split(separator: "\n").map(String.init)
  }
}
