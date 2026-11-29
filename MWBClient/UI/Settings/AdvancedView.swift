import SwiftUI

struct AdvancedView: View {
  @Environment(SettingsStore.self) private var settings

  var body: some View {
    @Bindable var settings = settings

    Form {
      Section("Machine") {
        HStack {
          TextField("Machine Name", text: $settings.machineName)
            .textFieldStyle(.roundedBorder)
            .textContentType(.none)
            .autocorrectionDisabled()
        }

        Text("This name is displayed to the connected Windows machine.")
          .foregroundStyle(.secondary)
          .font(.caption)
      }

      Section("Security & Power") {
        Toggle("Same Subnet Only", isOn: $settings.sameSubnetOnly)
        Text("Only allow connections from machines on the same local subnet.")
          .font(.caption)
          .foregroundStyle(.secondary)

        Toggle("Validate Remote IP (DNS)", isOn: $settings.validateRemoteIP)
        Text("Perform reverse DNS lookup to verify the remote machine's hostname.")
          .font(.caption)
          .foregroundStyle(.secondary)

        Toggle("Block Remote Screen Saver", isOn: $settings.blockScreenSaver)
        Text("Periodically send 'Awake' packets to prevent the remote screen from sleeping while you are active.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Section("About") {
        HStack {
          Text("Version")
          Spacer()
          if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            Text(version)
              .foregroundStyle(.secondary)
          } else {
            Text("Unknown")
              .foregroundStyle(.secondary)
          }
        }
        HStack {
          Text("Maintainer")
          Spacer()
          Text("EdgeNeko")
            .foregroundStyle(.secondary)
        }
        HStack {
          Text("Original author")
          Spacer()
          Text("Somiona")
            .foregroundStyle(.secondary)
        }
        HStack {
          Text("GitHub")
          Spacer()
          Link("github.com/\(VersionChecker.repository)", destination: VersionChecker.repositoryURL)
          .buttonStyle(.plain)
          .foregroundStyle(.blue)
        }
        VStack(alignment: .leading, spacing: 4) {
          Text("Disclaimer")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(
            "This project is independent and is not affiliated with or endorsed by Microsoft. It interoperates with the PowerToys Mouse Without Borders protocol by studying the published open-source implementation at microsoft/PowerToys."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }

      Section("Developer") {
        VStack(alignment: .leading, spacing: 4) {
          Toggle("Enable Debug Logging", isOn: $settings.debugLogging)
          Text(
            "Emits verbose protocol and connection logs to Console.app for troubleshooting. Leave off for better performance."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        LogConsoleView()
      }
    }
    .formStyle(.grouped)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .navigationTitle("Advanced")
  }
}
