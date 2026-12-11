import Foundation

#if arch(arm64)
import Virtualization
#endif

/// Opt-in extras for one repository's Linux runners. Both are off by default, which keeps the
/// stock runner: an arm64 container whose jobs can't start Docker or run x86-64 programs.
///
/// Each option the repository turns on adds a `runs-on` label (`labels`), so a workflow that
/// needs it can say so and never lands on a runner without it — the job waits for one instead
/// of failing partway through.
public struct LinuxRunnerOptions: Codable, Equatable, Sendable {
  /// Start a Docker daemon inside each job's VM, so `docker` commands, `services:` and
  /// `jobs.<id>.container` work the way they do on GitHub-hosted Linux runners.
  ///
  /// Docker needs the container to hold every Linux capability (`--cap-add ALL`), the same
  /// power Docker-in-Docker asks for with `--privileged`. That power stays inside the job's
  /// own lightweight VM, which has its own kernel and nothing of the Mac mounted, and the
  /// stock image already gives the job root through passwordless `sudo`. It is still more
  /// for a hostile workflow to work with, so it is off unless a repository opts in.
  public var docker: Bool

  /// Let the job's VM run x86-64 Linux programs through Rosetta (`--rosetta`), and with
  /// `docker` on, `--platform linux/amd64` images and builds. The runner itself stays arm64:
  /// only programs a job explicitly asks for as x86-64 run translated, and slower than native.
  public var rosetta: Bool

  public init(docker: Bool = false, rosetta: Bool = false) {
    self.docker = docker
    self.rosetta = rosetta
  }

  /// A key that's missing decodes as off, so a plan saved by an older (or newer) build loads.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    docker = try container.decodeIfPresent(Bool.self, forKey: .docker) ?? false
    rosetta = try container.decodeIfPresent(Bool.self, forKey: .rosetta) ?? false
  }

  /// The `runs-on` label `docker` adds.
  public static let dockerLabel = "docker"
  /// The `runs-on` label `rosetta` adds.
  public static let rosettaLabel = "rosetta"

  /// The labels these options add to the runner's own, in a fixed order.
  public var labels: [String] {
    (docker ? [Self.dockerLabel] : []) + (rosetta ? [Self.rosettaLabel] : [])
  }

  /// These options as this Mac can honor them: Rosetta drops out (with its label) when it isn't
  /// installed, so a runner never advertises a capability it can't provide.
  public func resolved(rosettaInstalled: Bool) -> LinuxRunnerOptions {
    LinuxRunnerOptions(docker: docker, rosetta: rosetta && rosettaInstalled)
  }

  /// Whether this Mac can give Linux VMs Rosetta: Virtualization's own answer, the share Apple
  /// `container --rosetta` hands the VM. (Rosetta's install path differs across macOS
  /// releases, so a file check isn't reliable.)
  public static func rosettaInstalled() -> Bool {
    #if arch(arm64)
    return VZLinuxRosettaDirectoryShare.availability == .installed
    #else
    return false
    #endif
  }

  /// The container command for a job with `docker` on: start Docker in the background while
  /// the runner agent connects, then hand over to the agent (`exec`, so the agent's exit code
  /// is still the container's, which is how the provider learns the job ended).
  ///
  /// The stock runner image ships `dockerd`, `containerd`, `runc` and buildx, and puts the
  /// `runner` user in the `docker` group, but it has no `iptables`, which dockerd needs for
  /// container networking: that is installed first (about 13 s, measured 2026-12-11), unless
  /// the image already has it. A job-started hook (`ACTIONS_RUNNER_HOOK_JOB_STARTED`, which
  /// the agent runs before a job's first step) waits for Docker, so the job's first `docker`
  /// command, or `services:` and `container:`, find the daemon up; if Docker didn't start, the
  /// hook puts a warning and the setup log in the job's log rather than failing a job that
  /// may not need Docker at all.
  public static func dockerEntrypoint(
    runScript: String, stateDirectory: String = "/tmp"
  ) -> String {
    let log = "\(stateDirectory)/mactions-docker.log"
    let daemonLog = "\(stateDirectory)/mactions-dockerd.log"
    let ready = "\(stateDirectory)/mactions-docker.ready"
    let failed = "\(stateDirectory)/mactions-docker.failed"
    let hook = "\(stateDirectory)/mactions-job-started.sh"
    return """
      (
        set -e
        command -v dockerd > /dev/null || { echo "This runner image has no dockerd."; exit 1; }
        if ! command -v iptables > /dev/null; then
          sudo apt-get -o Acquire::Retries=3 update -qq
          sudo DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -y -qq iptables
        fi
        sudo dockerd > \(daemonLog) 2>&1 &
        for _ in $(seq 150); do
          if docker info > /dev/null 2>&1; then exit 0; fi
          sleep 0.2
        done
        echo "dockerd didn't answer within 30 seconds; its log is \(daemonLog)."
        exit 1
      ) > \(log) 2>&1 && touch \(ready) || touch \(failed) &
      cat > \(hook) << 'HOOK'
      for _ in $(seq 180); do
        if [ -e \(ready) ]; then
          version=$(docker version --format '{{.Server.Version}}')
          echo "Docker $version is running in this job's VM."
          exit 0
        fi
        if [ -e \(failed) ]; then break; fi
        sleep 0.5
      done
      if [ -e \(failed) ]; then
        echo "::warning title=Docker unavailable::Mactions couldn't start Docker in this job's VM."
      else
        echo "::warning title=Docker not ready::Docker was still starting after 90 seconds."
      fi
      cat \(log)
      exit 0
      HOOK
      export ACTIONS_RUNNER_HOOK_JOB_STARTED=\(hook)
      exec \(runScript)
      """
  }
}
