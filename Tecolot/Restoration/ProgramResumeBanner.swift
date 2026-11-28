//
//  ProgramResumeBanner.swift
//  Tecolot
//
//  Shows a bar at the bottom of a restored pane to ask before resuming
//  a program reported through OSC 7577.
//

import AppKit
import TecolotSessionDirectory

final class ProgramResumeBanner: NSView {
    private let label = NSTextField(labelWithString: "")
    private let resumeButton = NSButton(title: "Resume", target: nil, action: nil)
    private let alwaysButton = NSButton(title: "", target: nil, action: nil)
    private let dismissButton = NSButton(title: "Dismiss", target: nil, action: nil)

    private var onResume: (() -> Void)?
    private var onAlwaysResume: (() -> Void)?
    private var onDismiss: (() -> Void)?
    private var defaultText = ""
    private var busyResetWorkItem: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1

        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for button in [resumeButton, alwaysButton, dismissButton] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.target = self
        }
        resumeButton.action = #selector(resumePressed)
        alwaysButton.action = #selector(alwaysPressed)
        dismissButton.action = #selector(dismissPressed)

        let stack = NSStackView(views: [label, resumeButton, alwaysButton, dismissButton])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.94).cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    deinit {
        busyResetWorkItem?.cancel()
    }

    var text: String {
        label.stringValue
    }

    func showBusyNotice(resetAfter: TimeInterval = 3.0) {
        busyResetWorkItem?.cancel()
        label.stringValue = "Pane is busy — finish or stop the running command before resuming."
        guard resetAfter > 0 else {
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.label.stringValue = self.defaultText
            self.busyResetWorkItem = nil
        }
        busyResetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + resetAfter, execute: work)
    }

    func configure(
        record: ProgramResumeRecord,
        paneDirectory: String?,
        remoteDestination: String?,
        onResume: @escaping () -> Void,
        onAlwaysResume: (() -> Void)?,
        onDismiss: @escaping () -> Void
    ) {
        let command = record.displayCommand
        let showCwd: String? = {
            guard let cwd = record.cwd, !cwd.isEmpty, cwd != paneDirectory else {
                return nil
            }
            return ProgramResumeHandoff.stripForbiddenControlCharacters(cwd)
        }()
        busyResetWorkItem?.cancel()
        busyResetWorkItem = nil
        if let showCwd {
            defaultText = "Resume \(command) in \(showCwd)?"
        } else {
            defaultText = "Resume \(command)?"
        }
        label.stringValue = defaultText
        var tooltipLines = ["Command: \(command)"]
        if let cwd = record.cwd {
            tooltipLines.append("Directory: \(ProgramResumeHandoff.stripForbiddenControlCharacters(cwd))")
        }
        if let remoteDestination {
            tooltipLines.append("Host: \(remoteDestination)")
        }
        toolTip = tooltipLines.joined(separator: "\n")

        let argv0 = record.argv.first ?? ""
        let canTrust = onAlwaysResume != nil && !ResumeTrustStore.isDenylisted(argv0)
        if canTrust {
            alwaysButton.title = "Always Resume \(ProgramResumeHandoff.stripForbiddenControlCharacters(argv0))"
            alwaysButton.isHidden = false
        } else {
            alwaysButton.isHidden = true
        }

        self.onResume = onResume
        self.onAlwaysResume = onAlwaysResume
        self.onDismiss = onDismiss
    }

    @objc private func resumePressed() {
        onResume?()
    }

    @objc private func alwaysPressed() {
        onAlwaysResume?()
    }

    @objc private func dismissPressed() {
        onDismiss?()
    }
}
