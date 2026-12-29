import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Live, step-by-step USB Debugging + Google Advanced Protection onboarding guide.
/// Each step updates automatically as `adb track-devices` detects the phone and authorization.
struct USBOnboardingSheet: View {
    @Bindable var device: DeviceStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let readiness = device.usbReadiness
        let steps = USBReadinessEvaluator.onboardingSteps(for: readiness)

        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: readiness.isReady ? "checkmark.circle.fill" : "cable.connector")
                    .font(.title2)
                    .foregroundStyle(readiness.isReady ? .green : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("USB Debugging Setup")
                        .font(.title3.bold())
                    Text(readiness.headline)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Text(readiness.guidance)
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (readiness.isReady ? Color.green : Color.accentColor).opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 8)
                )

            VStack(alignment: .leading, spacing: 10) {
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: step.isCompleted ? "checkmark.circle.fill" : (step.isCurrent ? "arrow.right.circle.fill" : "circle"))
                            .foregroundStyle(step.isCompleted ? .green : (step.isCurrent ? Color.accentColor : .secondary))
                            .font(.title3)
                            .accessibilityLabel(step.isCompleted ? "Done" : (step.isCurrent ? "Current step" : "Not done"))

                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(step.id). \(step.title)")
                                .font(.headline)
                            Text(step.detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)

                            if let cmd = step.commandToCopy {
                                HStack(spacing: 8) {
                                    Text(cmd)
                                        .font(.callout.monospaced())
                                        .textSelection(.enabled)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

                                    CopyButton(text: cmd, label: "Copy", copiedLabel: "Copied!")
                                }
                                .padding(.top, 2)
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        step.isCurrent ? Color.accentColor.opacity(0.06) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                }
            }

            Divider()

            HStack {
                Button("Re-check ADB") {
                    device.refreshADBPath()
                    device.startMonitoringDevices()
                }
                Button("Restart ADB Server") {
                    Task { await device.restartADBServer() }
                }
                .disabled(device.resolvedADBPath == nil)

                Spacer()

                Button(readiness.isReady ? "Done" : "Close") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
