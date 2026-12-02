import SwiftUI

/// Explicit confirmation: changing a date picker never commits an assumed
/// 30-day allowance. The traveler supplies the duration they have confirmed.
struct StayCountdownSetupSheet: View {
    let preferences: UserPreferences
    let onDismiss: () -> Void
    @State private var entryDate: Date
    @State private var length: String
    @State private var isSaving = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(preferences: UserPreferences, onDismiss: @escaping () -> Void) {
        self.preferences = preferences
        self.onDismiss = onDismiss
        _entryDate = State(initialValue: min(preferences.visaEntryDate ?? Date(), Date()))
        _length = State(initialValue: preferences.visaLengthDays.map(String.init) ?? "")
    }

    private var validLength: Int? {
        guard let number = Int(length), (1...365).contains(number) else { return nil }
        return number
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(NSLocalizedString("cityos.visa.entryDate", comment: "Entry date"))
                            DatePicker(NSLocalizedString("cityos.visa.entryDate", comment: "Entry date"), selection: $entryDate, in: ...Date(), displayedComponents: .date)
                                .datePickerStyle(.graphical)
                                .labelsHidden()
                        }
                    } else {
                        DatePicker(NSLocalizedString("cityos.visa.entryDate", comment: "Entry date"), selection: $entryDate, in: ...Date(), displayedComponents: .date)
                    }
                    LabeledContent(NSLocalizedString("today.entry.days.label", comment: "Persistent stay length field label")) {
                        HStack(spacing: 8) {
                            TextField(NSLocalizedString("today.entry.days.example", comment: "Example stay length"), text: $length)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(minWidth: 68, maxWidth: 128, minHeight: 44)
                                .accessibilityLabel(NSLocalizedString("today.entry.days", comment: "Confirmed stay length in days"))
                            Text(NSLocalizedString("today.entry.days.unit", comment: "Days unit"))
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text(NSLocalizedString("today.entry.explanation", value: "Use the stay length you have confirmed. This personal countdown does not determine visa or tax eligibility.", comment: "Countdown scope"))
                }
            }
            .disabled(isSaving)
            .navigationTitle(NSLocalizedString("today.header.setEntryDate", comment: "Set entry date"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("action.cancel", comment: "Cancel"), action: onDismiss).disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("action.save", value: "Save", comment: "Save")) {
                        guard let validLength, !isSaving else { return }
                        isSaving = true
                        preferences.visaLengthDays = validLength
                        preferences.visaEntryDate = entryDate
                        Task {
                            // Keep an enabled reminder aligned with the new dates;
                            // this never asks for fresh notification permission.
                            await ComplianceService(preferences: preferences).syncVisaReminder()
                            isSaving = false
                            onDismiss()
                        }
                    }
                    .disabled(validLength == nil || isSaving)
                }
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled()
    }
}

// MARK: - StayCountdownControl

/// The visa/183-day self-computation trailer. When the traveler has entered
/// their entry date, show the big mono counters + a reminder toggle; otherwise
/// let them set entry date + visa length inline (the only kit input the app
/// stores locally, PRD §5.2).
struct StayCountdownControl: View {
    @Bindable var preferences: UserPreferences
    let complianceService: ComplianceService

    @Environment(\.colorScheme) private var colorScheme
    @State private var showsSetup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let state = complianceService.state() {
                counters(state)
            }
            if preferences.visaEntryDate != nil || preferences.visaReminderEnabled {
                Toggle(isOn: $preferences.visaReminderEnabled) {
                    Text(NSLocalizedString("cityos.visa.reminder.toggle", comment: "到期提醒"))
                        .ctBody(13, .medium)
                        .foregroundStyle(primaryText)
                }
                .tint(CT.accent)
                .onChange(of: preferences.visaReminderEnabled) { _, _ in
                    Task { await complianceService.syncVisaReminder() }
                }
            }
            Button {
                showsSetup = true
            } label: {
                HStack(spacing: 10) {
                    Label(NSLocalizedString(
                        preferences.visaEntryDate == nil ? "today.header.setEntryDate" : "today.entry.edit",
                        value: preferences.visaEntryDate == nil ? "Set entry date" : "Edit countdown",
                        comment: "Explicit stay confirmation"), systemImage: "calendar")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(CT.actionTintAdaptive)
        }
        .sheet(isPresented: $showsSetup) {
            StayCountdownSetupSheet(preferences: preferences) { showsSetup = false }
        }
    }

    private func counters(_ state: ComplianceService.State) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                counter(
                    value: state.visaDaysRemaining,
                    label: NSLocalizedString("cityos.visa.daysLeft", comment: "剩 N 天签证"),
                    isCritical: state.isCritical
                )
                counter(
                    value: state.taxDaysRemaining,
                    label: NSLocalizedString("cityos.visa.taxLine", comment: "距 183 天税务线 M 天"),
                    isCritical: false
                )
            }
        }
    }

    private func counter(value: Int, label: String, isCritical: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .ctMono(26, .bold)
                .foregroundStyle(isCritical ? CT.warningText : CT.accent)
                .contentTransition(.numericText())
            Text(label)
                .ctBody(10.5)
                .foregroundStyle(CT.fgMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(label): \(value)"))
    }

    private var primaryText: Color { colorScheme == .dark ? CT.fgPrimaryDark : CT.fgPrimary }
}
