import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct FootprintFilmSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var model: FootprintFilmViewModel
    @State private var recorder = FootprintRecorder.shared
    @State private var showAdjust = false

    init(draft: FootprintFilmDraft) {
        _model = State(initialValue: FootprintFilmViewModel(draft: draft))
    }

    var body: some View {
        @Bindable var bindable = model
        GeometryReader { geo in
            VStack(spacing: 0) {
                header
                phaseBody(geo: geo)
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 8)
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .tint(CompanionHomeStyle.accent)
        .task {
            model.reduceMotion = reduceMotion
            model.startIfNeeded()
        }
        .onChange(of: reduceMotion) { _, value in model.applyReduceMotion(value) }
        .onChange(of: scenePhase) { _, value in if value == .active { model.refreshOnActivate() } }
        .onChange(of: recorder.journalSnapshot) { _, snapshot in model.handleSnapshotChange(snapshot) }
        .sheet(item: $bindable.shareRequest, onDismiss: { model.shareFinished(false) }) { request in
            FootprintFilmShareView(items: [request.url]) { completed in
                model.shareFinished(completed)
            }
        }
        .sheet(isPresented: $showAdjust) {
            FootprintFilmAdjustSheet(model: model)
        }
        .sheet(isPresented: $bindable.isFileExporterPresented,
               onDismiss: { if model.fileExportURL != nil { model.fileExportFinished(false) } }) {
            if let url = model.fileExportURL {
                FootprintFilmDocumentExportView(url: url) { completed in
                    model.isFileExporterPresented = false
                    model.fileExportFinished(completed)
                }
            }
        }
        .onDisappear { model.shutdown() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(model.copy.text("close")) { close() }
                .font(.subheadline.weight(.medium))
                .frame(minWidth: 58, minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("footprints.film.close")
            Spacer(minLength: 4)
            Text(model.copy.text("title"))
                .font(.system(.headline, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(model.copy.text("adjust")) {
                model.setPlaying(false)
                showAdjust = true
            }
            .font(.subheadline.weight(.medium))
            .frame(minWidth: 58, minHeight: 44, alignment: .trailing)
            .disabled(model.phase != .ready || model.isExporting)
            .accessibilityIdentifier("footprints.film.adjust")
        }
        .frame(minHeight: 48)
    }

    private func close() {
        model.cancelExport()
        model.setPlaying(false)
        dismiss()
    }

    @ViewBuilder
    private func phaseBody(geo: GeometryProxy) -> some View {
        switch model.phase {
        case .loading:
            Spacer(minLength: 0)
            ProgressView().controlSize(.large).tint(CompanionHomeStyle.accent)
            Spacer(minLength: 0)
        case .privacyError:
            statusView(icon: "exclamationmark.triangle", message: model.copy.text("privacyUnavailable"),
                       button: model.copy.text("retry")) { model.retryPrivacy() }
        case .empty:
            statusView(icon: "film.slash", message: model.copy.text("empty"),
                       button: model.copy.text("emptyBack")) { dismiss() }
        case .changed:
            statusView(icon: "clock.arrow.circlepath", message: model.copy.text("changed"),
                       button: model.copy.text("reload")) { dismiss() }
        case .ready:
            readyBody(geo: geo)
        }
    }

    private func statusView(icon: String, message: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            Image(systemName: icon)
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(.body, design: .serif))
                .foregroundStyle(CompanionHomeStyle.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
            Button(button, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(minHeight: 48)
                .accessibilityIdentifier("footprints.film.statusAction")
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func readyBody(geo: GeometryProxy) -> some View {
        let filmWidth: CGFloat = {
            let maxWidth = max(160, geo.size.width - 36)
            if typeSize.isAccessibilitySize { return min(maxWidth, 300) }
            let byHeight = max(220, geo.size.height - 335) * 9.0 / 16.0
            return min(maxWidth, byHeight)
        }()
        let filmHeight = filmWidth * 16.0 / 9.0
        return ScrollView {
            VStack(spacing: 8) {
                filmPreview(width: filmWidth, height: filmHeight)
                playerBar
                privacyBlock
                bottomArea
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 4)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func filmPreview(width: CGFloat, height: CGFloat) -> some View {
        Button { model.togglePlayback() } label: {
            ZStack {
                Rectangle().fill(Color(red: 0.04, green: 0.16, blue: 0.17))
                if let image = model.previewImage {
                    Image(decorative: image, scale: 1, orientation: .up)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(9.0 / 16.0, contentMode: .fit)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: width, height: height)
            .clipShape(.rect(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20)
                    .stroke(Color.black.opacity(0.08), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.16), radius: 14, x: 0, y: 8)
            .contentShape(RoundedRectangle(cornerRadius: 20))
            .privacySensitive()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(model.copy.text("previewA11y")))
        .accessibilityValue(Text(model.copy.format("currentClip", [model.currentClipTitle])))
        .accessibilityHint(Text(model.isPlaying ? model.copy.text("pause") : model.copy.text("play")))
        .accessibilityIdentifier("footprints.film.preview")
    }

    private var playerBar: some View {
        let upper = max(1.0 / Double(model.fps), model.totalSeconds - 1.0 / Double(model.fps))
        return HStack(spacing: 8) {
            Button { model.togglePlayback() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : (model.isAtEnd ? "arrow.counterclockwise" : "play.fill"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.isExporting)
            .accessibilityLabel(Text(model.isPlaying ? model.copy.text("pause") : (model.isAtEnd ? model.copy.text("replay") : model.copy.text("play"))))
            .accessibilityIdentifier("footprints.film.playPause")
            Slider(value: Binding(get: { model.currentSeconds }, set: { model.scrub(toSeconds: $0) }),
                   in: 0...upper, step: 1.0 / Double(model.fps)) { editing in
                if editing { model.beginScrub() } else { model.endScrub() }
            }
            .tint(CompanionHomeStyle.accent)
            .disabled(model.isExporting)
            .accessibilityLabel(Text(model.copy.text("scrub")))
            .accessibilityValue(Text(model.copy.format("scrubValue", [
                String(Int(model.currentSeconds.rounded(.down))),
                String(Int(model.totalSeconds.rounded(.up)))
            ])))
            .accessibilityIdentifier("footprints.film.scrub")
            Text(model.formattedTime)
                .font(.caption.monospacedDigit())
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
    }

    private var privacyBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
            layout {
                Text(model.includesRoute ? model.copy.text("mode.route") : model.copy.text("mode.stage"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                Toggle(model.copy.text("routeToggle"), isOn: Binding(get: { model.includesRoute },
                                                                     set: { model.setRoute($0) }))
                    .font(.subheadline.weight(.medium))
                    .toggleStyle(SwitchToggleStyle(tint: CompanionHomeStyle.accent))
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!model.routeAvailable || model.isExporting)
                    .opacity(model.routeAvailable ? 1 : 0.52)
                    .accessibilityIdentifier("footprints.film.routeToggle")
            }
            HStack(alignment: .top, spacing: 10) {
                if model.includesRoute, let route = model.routeGeometry {
                    FilmRouteGlyph(runs: route.runs)
                        .frame(width: 50, height: 50)
                        .background(Color(red: 0.98, green: 0.95, blue: 0.86), in: .rect(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(CompanionHomeStyle.line, lineWidth: 1))
                        .accessibilityLabel(Text(model.copy.text("routeOverview")))
                        .accessibilityIdentifier("footprints.film.routeOverview")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.includesRoute ? model.copy.text("range.route") : model.copy.text("range.stage"))
                        .font(.footnote)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.routeAvailable {
                        Text(model.copy.text("routeUnavailable"))
                            .font(.caption)
                            .foregroundStyle(CompanionHomeStyle.secondaryInk.opacity(0.85))
                    }
                    if model.showChangedNotice {
                        Text(model.copy.text("changed"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(FootprintStyle.accent)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).stroke(CompanionHomeStyle.line, lineWidth: 1)
        }
    }

    @ViewBuilder
    private var bottomArea: some View {
        VStack(spacing: 8) {
            switch model.exportState {
            case .preparing:
                exportProgress(preparing: true, progress: 0)
            case .writing(let progress, _, _):
                exportProgress(preparing: false, progress: progress)
            case .idle:
                actionButtons
            }
            if let notice = model.photosNotice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(model.photosNoticeIsError ? Color(red: 0.68, green: 0.22, blue: 0.12) : CompanionHomeStyle.secondaryInk)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("footprints.film.photosNotice")
                if model.photosNoticeIsError, model.fileExportURL != nil {
                    Button(model.copy.text("saveFiles")) { model.isFileExporterPresented = true }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("footprints.film.saveFiles")
                }
            } else if model.isSavingPhotos {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(model.copy.text("savePhotos"))
                        .font(.footnote)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                .frame(minHeight: 24)
            }
            if let metrics = model.qaMetrics {
                Text(metrics)
                    .font(.caption2)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("footprints.film.qaMetrics")
            }
        }
    }

    private var actionButtons: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button { model.beginShare() } label: {
                Label(model.copy.text("share"), systemImage: "square.and.arrow.up")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.isExporting || model.isSavingPhotos)
            .accessibilityIdentifier("footprints.film.share")
            Button { model.beginSavePhotos() } label: {
                Label(model.isSavedCurrent ? model.copy.text("savedPhotos") : model.copy.text("savePhotos"),
                      systemImage: model.isSavedCurrent ? "checkmark.circle.fill" : "photo.on.rectangle")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil, minHeight: 48)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(model.isExporting || model.isSavingPhotos || model.isSavedCurrent)
            .accessibilityIdentifier("footprints.film.savePhotos")
        }
    }

    private func exportProgress(preparing: Bool, progress: Double) -> some View {
        VStack(spacing: 8) {
            if preparing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(model.copy.text("preparing"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(CompanionHomeStyle.ink)
                }
                .frame(minHeight: 28)
            } else {
                ProgressView(value: min(1, max(0, progress)))
                    .tint(CompanionHomeStyle.accent)
                    .frame(maxWidth: .infinity)
                Text(model.copy.format("exporting", [String(Int((progress * 100).rounded(.down)))]))
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .accessibilityIdentifier("footprints.film.exportProgress")
            }
            Button(model.copy.text("cancel")) { model.cancelExport() }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .frame(minHeight: 44)
                .accessibilityIdentifier("footprints.film.cancelExport")
        }
        .frame(maxWidth: .infinity)
    }
}

struct FilmRouteGlyph: View {
    let runs: [FootprintFilmRouteGeometry.Run]
    var stroke: Color = Color(red: 0.91, green: 0.33, blue: 0.20)

    var body: some View {
        Canvas { context, size in
            let points = runs.flatMap(\.points)
            guard let first = points.first else { return }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            let pad: CGFloat = 9
            let spanX = max(1, maxX - minX), spanY = max(1, maxY - minY)
            let scale = min(Double(size.width - pad * 2) / spanX, Double(size.height - pad * 2) / spanY)
            let drawW = spanX * scale, drawH = spanY * scale
            let originX = (Double(size.width) - drawW) / 2
            let originY = (Double(size.height) - drawH) / 2
            for run in runs {
                guard run.points.count > 1 else { continue }
                var path = Path()
                for (index, p) in run.points.enumerated() {
                    let x = originX + (p.x - minX) * scale
                    let y = originY + drawH - (p.y - minY) * scale
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(path, with: .color(Color(red: 1, green: 0.97, blue: 0.88)),
                               style: StrokeStyle(lineWidth: 5.5, lineCap: .round, lineJoin: .round))
                context.stroke(path, with: .color(stroke),
                               style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - System share & document export bridges

struct FootprintFilmShareView: UIViewControllerRepresentable {
    let items: [URL]
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            DispatchQueue.main.async { context.coordinator.finish(completed) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        if let popover = controller.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
    }

    final class Coordinator {
        let onFinish: (Bool) -> Void
        private var didFinish = false
        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }
        func finish(_ completed: Bool) {
            guard !didFinish else { return }
            didFinish = true
            onFinish(completed)
        }
    }
}

struct FootprintFilmDocumentExportView: UIViewControllerRepresentable {
    let url: URL
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void
        private var didFinish = false
        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }
        private func finish(_ completed: Bool) {
            guard !didFinish else { return }
            didFinish = true
            DispatchQueue.main.async { self.onFinish(completed) }
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(true)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(false)
        }
    }
}
