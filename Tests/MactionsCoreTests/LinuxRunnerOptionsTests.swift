import XCTest

@testable import MactionsCore

/// Pins the opt-in Linux extras (Docker, Rosetta): the `runs-on` labels they add, that plans
/// saved without them still load, what they add to the `container run` command, and — by
/// running it against stub commands — that the Docker entrypoint hands over to the agent with
/// the agent's exit code and reports Docker's state through the job-started hook.
final class LinuxRunnerOptionsTests: XCTestCase {

  // MARK: Labels and Rosetta

  func testLabelsFollowTheOptionsInAFixedOrder() {
    XCTAssertEqual(LinuxRunnerOptions().labels, [])
    XCTAssertEqual(LinuxRunnerOptions(docker: true).labels, ["docker"])
    XCTAssertEqual(LinuxRunnerOptions(rosetta: true).labels, ["rosetta"])
    XCTAssertEqual(LinuxRunnerOptions(docker: true, rosetta: true).labels, ["docker", "rosetta"])
  }

  func testRosettaDropsOutWhenTheMacLacksIt() {
    let both = LinuxRunnerOptions(docker: true, rosetta: true)
    XCTAssertEqual(both.resolved(rosettaInstalled: true), both)
    XCTAssertEqual(both.resolved(rosettaInstalled: false), LinuxRunnerOptions(docker: true))
  }

  // MARK: Saved plans

  func testMissingKeysDecodeAsOff() throws {
    let docker = try JSONDecoder().decode(
      LinuxRunnerOptions.self, from: Data(#"{"docker": true}"#.utf8))
    XCTAssertEqual(docker, LinuxRunnerOptions(docker: true))
    let none = try JSONDecoder().decode(LinuxRunnerOptions.self, from: Data("{}".utf8))
    XCTAssertEqual(none, LinuxRunnerOptions())
  }

  func testPlatformConfigSavedBeforeTheOptionsLoadsWithNone() throws {
    let legacy = Data(
      #"{"enabled": true, "count": 2, "labels": ["self-hosted", "Linux", "ARM64", "mactions"]}"#
        .utf8)
    let config = try JSONDecoder().decode(PlatformConfig.self, from: legacy)
    XCTAssertNil(config.linux)
    XCTAssertEqual(config.linuxOptions, LinuxRunnerOptions())
    XCTAssertEqual(
      config.runnerLabels(for: .linux, rosettaInstalled: true), RunnerOS.linux.defaultLabels)
  }

  func testPlatformConfigRoundTripsItsOptions() throws {
    let config = PlatformConfig(
      enabled: true, count: 1, labels: RunnerOS.linux.defaultLabels,
      linux: LinuxRunnerOptions(docker: true, rosetta: true))
    let decoded = try JSONDecoder().decode(PlatformConfig.self, from: JSONEncoder().encode(config))
    XCTAssertEqual(decoded, config)
  }

  // MARK: Runner labels

  func testRunnerLabelsAddTheExtrasOnLinuxOnly() {
    let options = LinuxRunnerOptions(docker: true, rosetta: true)
    let linux = PlatformConfig(
      enabled: true, count: 1, labels: RunnerOS.linux.defaultLabels, linux: options)
    XCTAssertEqual(
      linux.runnerLabels(for: .linux, rosettaInstalled: true),
      RunnerOS.linux.defaultLabels + ["docker", "rosetta"])
    XCTAssertEqual(
      linux.runnerLabels(for: .linux, rosettaInstalled: false),
      RunnerOS.linux.defaultLabels + ["docker"])
    // Other platforms never advertise Linux extras, even if a plan carried them.
    let mac = PlatformConfig(
      enabled: true, count: 1, labels: RunnerOS.macOS.defaultLabels, linux: options)
    XCTAssertEqual(
      mac.runnerLabels(for: .macOS, rosettaInstalled: true), RunnerOS.macOS.defaultLabels)
  }

  func testAJobThatAsksForDockerOnlyMatchesRunnersWithIt() {
    let docker = PlatformConfig(
      enabled: true, count: 1, labels: RunnerOS.linux.defaultLabels,
      linux: LinuxRunnerOptions(docker: true)
    ).runnerLabels(for: .linux, rosettaInstalled: true)
    let job = ["self-hosted", "Linux", "ARM64", "mactions", "docker"]
    XCTAssertTrue(jobLabelsMatchRunner(job: job, runner: docker))
    XCTAssertFalse(jobLabelsMatchRunner(job: job, runner: RunnerOS.linux.defaultLabels))
    // A job that doesn't ask for Docker still runs on a runner that has it.
    XCTAssertTrue(jobLabelsMatchRunner(job: RunnerOS.linux.defaultLabels, runner: docker))
  }

  // MARK: `container run`

  func testDockerAddsEveryCapabilityAndStartsTheDaemonBeforeTheAgent() throws {
    let cli = ContainerCLI(executable: "/usr/local/bin/container")
    let args = cli.runArgs(
      name: "mactions-xyz", image: "img:2", label: "mactions", cpus: 2, memoryGB: 6,
      options: LinuxRunnerOptions(docker: true))
    XCTAssertEqual(
      Array(args.prefix(12)),
      [
        "run", "--rm", "--name", "mactions-xyz", "--label", "mactions",
        "--cpus", "2", "--memory", "6g", "--cap-add", "ALL",
      ])
    XCTAssertFalse(args.contains("--rosetta"))
    let image = try XCTUnwrap(args.firstIndex(of: "img:2"))
    XCTAssertEqual(Array(args[(image + 1)...].prefix(2)), ["/bin/bash", "-c"])
    XCTAssertEqual(
      args.last, LinuxRunnerOptions.dockerEntrypoint(runScript: ContainerCLI.runScript))
    // The JIT secret still rides in by name only, and nothing of the Mac is mounted.
    XCTAssertTrue(args.contains("ACTIONS_RUNNER_INPUT_JITCONFIG"))
    XCTAssertFalse(args.contains("-v"))
    XCTAssertFalse(args.contains("--mount"))
  }

  func testRosettaAloneKeepsTheStockCommand() {
    let cli = ContainerCLI(executable: "/usr/local/bin/container")
    let args = cli.runArgs(
      name: "mactions-xyz", image: "img:2", label: "mactions", cpus: 2, memoryGB: 6,
      options: LinuxRunnerOptions(rosetta: true))
    XCTAssertTrue(args.contains("--rosetta"))
    XCTAssertFalse(args.contains("--cap-add"))
    XCTAssertEqual(Array(args.suffix(2)), ["img:2", "/home/runner/run.sh"])
  }

  func testNoOptionsIsTheStockRunner() {
    let cli = ContainerCLI(executable: "/usr/local/bin/container")
    XCTAssertEqual(
      cli.runArgs(
        name: "mactions-xyz", image: "img:2", label: "mactions", cpus: 2, memoryGB: 6,
        options: LinuxRunnerOptions()),
      cli.runArgs(name: "mactions-xyz", image: "img:2", label: "mactions", cpus: 2, memoryGB: 6))
  }

  func testFactoryCarriesOneRepositorysOptions() {
    let factory = LinuxContainerProviderFactory(
      image: "img", cli: ContainerCLI(executable: "/usr/local/bin/container"))
    XCTAssertEqual(factory.options, LinuxRunnerOptions())
    let docker = factory.with(options: LinuxRunnerOptions(docker: true))
    XCTAssertEqual(docker.options, LinuxRunnerOptions(docker: true))
    XCTAssertEqual(docker.kind, factory.kind)
  }

  // MARK: Docker entrypoint, run against stub commands

  func testEntrypointIsValidBash() throws {
    let script = LinuxRunnerOptions.dockerEntrypoint(runScript: ContainerCLI.runScript)
    let result = try Shell.run("/bin/bash", ["-n", "-c", script], timeout: 10)
    XCTAssertTrue(result.ok, result.stderr)
    XCTAssertTrue(script.hasSuffix("exec /home/runner/run.sh"))
  }

  func testEntrypointStartsDockerThenExecsTheAgentWithItsExitCode() throws {
    let sandbox = try Sandbox(stubs: [
      "sudo": #"exec env "$@""#,
      "iptables": "exit 0",
      "apt-get": #"echo "$*" >> "$SANDBOX/apt-get.calls""#,
      "dockerd": #"touch "$SANDBOX/dockerd.started""#,
      "docker": Self.dockerStub,
    ])
    let status = try sandbox.runEntrypoint()
    XCTAssertEqual(status, 7, "the agent's exit code is the container's")
    XCTAssertEqual(sandbox.read("hook.path"), sandbox.state + "/mactions-job-started.sh\n")
    XCTAssertEqual(sandbox.read("hook.out"), "Docker 29.0.0 is running in this job's VM.\n")
    XCTAssertEqual(sandbox.read("hook.status"), "0\n")
    XCTAssertNil(sandbox.read("apt-get.calls"), "iptables was already there")
  }

  func testEntrypointInstallsIptablesWhenTheImageLacksIt() throws {
    let sandbox = try Sandbox(stubs: [
      "sudo": #"exec env "$@""#,
      "apt-get": #"echo "$*" >> "$SANDBOX/apt-get.calls""#,
      "dockerd": #"touch "$SANDBOX/dockerd.started""#,
      "docker": Self.dockerStub,
    ])
    XCTAssertEqual(try sandbox.runEntrypoint(), 7)
    let calls = sandbox.read("apt-get.calls") ?? ""
    XCTAssertTrue(calls.contains("update -qq"), calls)
    XCTAssertTrue(calls.contains("install -y -qq iptables"), calls)
    XCTAssertEqual(sandbox.read("hook.out"), "Docker 29.0.0 is running in this job's VM.\n")
  }

  func testEntrypointWarnsInTheJobLogWhenDockerCantStart() throws {
    // No dockerd stub: an image without Docker. The job still runs, with a warning.
    let sandbox = try Sandbox(stubs: [
      "sudo": #"exec env "$@""#,
      "iptables": "exit 0",
      "docker": Self.dockerStub,
    ])
    XCTAssertEqual(try sandbox.runEntrypoint(), 7)
    let hook = sandbox.read("hook.out") ?? ""
    XCTAssertTrue(hook.contains("::warning title=Docker unavailable::"), hook)
    XCTAssertTrue(hook.contains("This runner image has no dockerd."), hook)
    XCTAssertEqual(sandbox.read("hook.status"), "0\n", "a warning, not a failed job")
  }

  func testEntrypointWarnsWhenDockerStopsAnsweringAfterItStarted() throws {
    // The agent runs hooks under `bash -e`: a failing `docker version` must not fail the job.
    let sandbox = try Sandbox(stubs: [
      "sudo": #"exec env "$@""#,
      "iptables": "exit 0",
      "dockerd": #"echo "dockerd went away" ; touch "$SANDBOX/dockerd.started""#,
      "docker": #"[ "$1" = info ] && [ -e "$SANDBOX/dockerd.started" ]"#,
    ])
    XCTAssertEqual(try sandbox.runEntrypoint(), 7)
    let hook = sandbox.read("hook.out") ?? ""
    XCTAssertTrue(hook.contains("::warning title=Docker stopped::"), hook)
    XCTAssertTrue(hook.contains("dockerd went away"), "dockerd's log is in the job's log")
    XCTAssertEqual(sandbox.read("hook.status"), "0\n")
  }

  func testEntrypointKeepsAnImagesOwnJobStartedHook() throws {
    let sandbox = try Sandbox(stubs: [
      "sudo": #"exec env "$@""#,
      "iptables": "exit 0",
      "dockerd": #"touch "$SANDBOX/dockerd.started""#,
      "docker": Self.dockerStub,
    ])
    let imageHook = try sandbox.script("image-hook.sh", #"echo "the image's hook ran"; exit 3"#)
    XCTAssertEqual(
      try sandbox.runEntrypoint(environment: ["ACTIONS_RUNNER_HOOK_JOB_STARTED": imageHook]), 7)
    XCTAssertEqual(sandbox.read("hook.path"), sandbox.state + "/mactions-job-started.sh\n")
    XCTAssertEqual(
      sandbox.read("hook.out"),
      "Docker 29.0.0 is running in this job's VM.\nthe image's hook ran\n")
    XCTAssertEqual(sandbox.read("hook.status"), "3\n", "the image's hook has the last word")
  }

  /// `docker info` succeeds once the stub daemon has started; `docker version` names it.
  private static let dockerStub = """
    case "$1" in
      info) [ -e "$SANDBOX/dockerd.started" ] ;;
      version) echo 29.0.0 ;;
      *) exit 1 ;;
    esac
    """

  /// A temporary directory with stub commands on `PATH`, a state directory for the
  /// entrypoint, and a fake agent that waits for Docker's setup to settle, runs the
  /// job-started hook the way the agent would (`bash -e -o pipefail`), records its exit
  /// status, and exits 7.
  private struct Sandbox {
    let root: String
    var state: String { root + "/state" }
    private var bin: String { root + "/bin" }
    private var agent: String { root + "/agent.sh" }

    init(stubs: [String: String]) throws {
      root = FileManager.default.temporaryDirectory
        .appendingPathComponent("mactions-entrypoint-\(UUID().uuidString)").path
      let fm = FileManager.default
      try fm.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
      try fm.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
      for (name, body) in stubs {
        try write("#!/bin/sh\n" + body + "\n", to: root + "/bin/" + name)
      }
      try write(
        """
        #!/bin/sh
        for _ in $(seq 100); do
          [ -e "$SANDBOX/state/mactions-docker.ready" ] && break
          [ -e "$SANDBOX/state/mactions-docker.failed" ] && break
          sleep 0.1
        done
        echo "$ACTIONS_RUNNER_HOOK_JOB_STARTED" > "$SANDBOX/hook.path"
        /bin/bash --noprofile --norc -e -o pipefail "$ACTIONS_RUNNER_HOOK_JOB_STARTED" \\
          > "$SANDBOX/hook.out" 2>&1
        echo $? > "$SANDBOX/hook.status"
        exit 7

        """, to: root + "/agent.sh")
    }

    /// Runs the entrypoint the way the container would (`bash -c`), with only the stubs
    /// and the system's own tools on `PATH`, plus `environment`. Returns its exit status.
    func runEntrypoint(environment: [String: String] = [:]) throws -> Int32 {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/bash")
      process.arguments = [
        "-c", LinuxRunnerOptions.dockerEntrypoint(runScript: agent, stateDirectory: state),
      ]
      process.environment = ["PATH": bin + ":/usr/bin:/bin", "SANDBOX": root]
        .merging(environment) { _, new in new }
      try process.run()
      let deadline = Date().addingTimeInterval(20)
      while process.isRunning && Date() < deadline { usleep(50_000) }
      if process.isRunning { process.terminate() }
      process.waitUntilExit()
      return process.terminationStatus
    }

    /// Writes an executable script into the sandbox and returns its path.
    func script(_ name: String, _ body: String) throws -> String {
      try write("#!/bin/bash\n" + body + "\n", to: root + "/" + name)
      return root + "/" + name
    }

    func read(_ name: String) -> String? {
      try? String(contentsOfFile: root + "/" + name, encoding: .utf8)
    }

    private func write(_ contents: String, to path: String) throws {
      try contents.write(toFile: path, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }
  }
}
