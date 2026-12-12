import PhotosUI
import SwiftUI

/// Edits an existing receipt: category, vendor, amount, work date, comments,
/// and optionally attaches/replaces the photo. Delegates all the file/CSV/
/// history bookkeeping to `SubmissionPipeline.updateEntry`.
struct EditReceiptView: View {
    let entry: HistoryEntry
    let onCancel: () -> Void
    let onComplete: () -> Void

    @StateObject private var categoryStore = CategoryStore.shared
    @State private var selectedCategory: String
    @State private var vendor: String
    @State private var amount: String
    @State private var workDate: Date
    @State private var comments = ""
    @State private var note: String
    /// Always concrete, even for a receipt saved before currencies were
    /// recorded: it opens on whatever that receipt was being shown in, and
    /// saving writes that down.
    @State private var currencyCode: String
    /// What the card actually charged in the home currency, for a foreign
    /// receipt — typed by the user, replacing the rate estimate in totals.
    /// Empty means "use the estimate".
    @State private var chargedAmount: String
    @State private var selectedVendorType: String
    @State private var customTypes: [String] = CustomVendorTypeStore.customTypes
    @State private var showAddCustomType = false
    @State private var newCustomTypeName = ""
    @State private var showManageCustomTypes = false
    @State private var message: String?
    @State private var isSaving = false
    /// Raised whenever `message` is set. The inline message sits near the
    /// bottom of the form, so a save started from the toolbar's Save — with
    /// the user still up by the photo — would otherwise fail out of sight.
    @State private var showSaveError = false

    /// Sentinel tags for the picker's action rows — never real stored
    /// values, just triggers for the text-entry prompt / management sheet.
    private static let addCustomTypeTag = "__add_custom_type__"
    private static let manageCustomTypesTag = "__manage_custom_types__"

    // A `PhotosPicker` nested inside a `Menu` renders as a row but never
    // actually presents — tapping it just dismisses the menu, silently doing
    // nothing. So both photo-library rows below are driven the same way as
    // every other picker in this app: a plain `Button` that flips one of
    // these flags, paired with a `.photosPicker(isPresented:)` modifier up
    // in `body`. Don't "simplify" these back into a nested `PhotosPicker`.
    @State private var showPhotoLibrary = false
    @State private var photoPickerItem: PhotosPickerItem?
    @State private var newPhotoData: Data?
    @State private var newPhotoImage: UIImage?
    @State private var newPhotoKind: ReceiptKind = .image
    @State private var deletePhoto = false
    @State private var showDeletePhotoConfirm = false
    @State private var showCamera = false
    @State private var showDocumentScanner = false
    @State private var showFileImporter = false
    @State private var showPreview = false

    /// Resolved against the entry as saved on disk, so this deliberately
    /// ignores an unsaved `newPhotoImage` — that one has no file to preview
    /// yet, and is already shown full-width inline.
    private var previewURLs: [URL] { ReceiptPreviewSheet.urls(for: entry) }

    @State private var showExtraPhotoLibrary = false
    @State private var extraPickerItems: [PhotosPickerItem] = []
    @State private var remainingExtraFiles: [String]
    /// Attachments added in this session, not saved yet: a small preview
    /// for the strip, and the JPEG that `save()` writes. The full-size
    /// photo isn't kept in memory — the zoom viewer decodes it from `data`
    /// only while it's open.
    @State private var newExtraImages: [(thumbnail: UIImage, data: Data)] = []
    /// The saved photo and attachments, decoded once, small, when the
    /// screen opens. These used to be read from disk and decoded at full
    /// size on every redraw — every letter typed into any field.
    @State private var savedPhotoPreview: UIImage?
    @State private var savedExtraPreviews: [String: UIImage] = [:]
    @State private var savedPreviewsLoaded = false
    @State private var showExtraCamera = false
    @State private var showExtraDocumentScanner = false

    /// Tapping a saved attachment thumbnail (`remainingExtraFiles`, which has
    /// a real file on disk) opens the same Quick Look machinery the main
    /// photo uses, pointed at just that one file.
    ///
    /// Held as a single optional value, not a `Bool` + separate optional:
    /// see the `.sheet(item:)` note in `body`.
    @State private var attachmentPreview: AttachmentPreviewTarget?

    /// Tapping a just-captured/picked attachment thumbnail (`newExtraImages`,
    /// in-memory only, not yet written to disk) can't go through Quick Look —
    /// there's no file for it yet — so it gets a plain fit-to-screen viewer.
    @State private var unsavedAttachmentPreview: UnsavedAttachmentPreviewTarget?

    /// What's printed on the receipt, offered under each field as one-tap
    /// fixes. Read on device when the screen opens, and again when the
    /// photo is replaced (`photoVersion`).
    @State private var candidates: ReceiptFieldCandidates?
    @State private var isReadingReceipt = false
    @State private var photoVersion = 0
    @State private var showReprocess = false

    init(entry: HistoryEntry, onCancel: @escaping () -> Void, onComplete: @escaping () -> Void) {
        self.entry = entry
        self.onCancel = onCancel
        self.onComplete = onComplete
        _selectedCategory = State(initialValue: entry.category)
        _vendor = State(initialValue: entry.vendor)
        _amount = State(initialValue: entry.amount)
        _note = State(initialValue: entry.note)
        _currencyCode = State(initialValue: entry.displayCurrencyCode())
        _chargedAmount = State(initialValue: entry.convertedIsActual ? entry.convertedAmount : "")
        _workDate = State(initialValue: EditReceiptView.parseWorkDate(entry.workDate))
        _remainingExtraFiles = State(initialValue: entry.extraFiles)
        _selectedVendorType = State(initialValue: entry.vendorType)
    }

    private var isPlaceholder: Bool { SubmissionPipeline.isPlaceholderLabel(entry.receiptLink) }

    /// "Scanned" matches the CSV's `Scanned_Date` column for receipts that
    /// actually have a file, but a manual entry never went through a scan at
    /// all, and calling it "Scanned" there would just be wrong. Live Text
    /// (`scannedTextLabel`) is the ambiguous case: text *was* lifted off a
    /// photo via the camera, so "Scanned" is arguably accurate — but
    /// `isPlaceholder` groups it with manual entry precisely because neither
    /// one has a retained file to show elsewhere in this screen, and treating
    /// it as scanned here while every other placeholder path says "Added"
    /// would be an inconsistent, one-off exception. Consistency with the
    /// rest of this view wins: both placeholder cases read "Added".
    private var scanDateLabel: String { isPlaceholder ? "Added" : "Scanned" }

    private var homeCode: String { AppCurrency.current.resolvedCode }

    /// The rate estimate shown as the charged field's placeholder — only
    /// while it still applies (same amount, currency and date as saved).
    private var estimatePlaceholder: String {
        guard !entry.convertedIsActual, entry.convertedCode == homeCode, !entry.convertedAmount.isEmpty,
              currencyCode == entry.currencyCode, amount == entry.amount else { return "Amount" }
        return entry.convertedAmount
    }

    /// Which rate the conversion used, and from when — so the figure can
    /// be checked: "Converted at ₹1 = $0.01079, the ECB rate for 20 Nov 2026."
    private var rateCaption: String {
        let howToOverride = "Type what your card statement shows to use that instead."
        guard !entry.convertedIsActual, !entry.exchangeRate.isEmpty, !entry.rateDate.isEmpty,
              entry.convertedCode == homeCode, currencyCode == entry.currencyCode, amount == entry.amount
        else { return "Totals use the rate on the receipt's date. \(howToOverride)" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = AppConstants.sheetDateFormat
        let day = formatter.date(from: entry.rateDate)?.formatted(date: .abbreviated, time: .omitted) ?? entry.rateDate
        let from = AppCurrency.symbol(forCode: entry.currencyCode)
        let to = AppCurrency.symbol(forCode: homeCode)
        return "Converted at \(from)1 = \(to)\(entry.exchangeRate), the European Central Bank rate for \(day). \(howToOverride)"
    }

    /// nil when the field wasn't touched, so the saved conversion is kept.
    private var chargedAmountForSave: String? {
        let initial = entry.convertedIsActual ? entry.convertedAmount : ""
        let typed = chargedAmount.trimmingCharacters(in: .whitespaces)
        return typed == initial ? nil : typed
    }

    private var currencyChoices: [String] {
        AppCurrency.pickerCodes.contains(currencyCode)
            ? AppCurrency.pickerCodes
            : [currencyCode] + AppCurrency.pickerCodes
    }

    private var canSave: Bool {
        !vendor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            // Accepts "$50.00" as well as "50.00": a receipt stored with
            // the symbol opened here with Save greyed out until it was deleted.
            && DuplicateDetectionService.amountValue(amount) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                photoSection
                attachmentsSection

                Section("Category") {
                    Picker("Category", selection: $selectedCategory) {
                        ForEach(categoryStore.categories, id: \.self) { Text($0) }
                    }
                    .adaptiveCategoryPickerStyle(count: categoryStore.categories.count)
                    .disabled(isSaving)
                }

                Section {
                    TextField("Merchant / Vendor", text: $vendor).disabled(isSaving)
                    vendorSuggestions
                    HStack {
                        Text(AppCurrency.symbol(forCode: currencyCode))
                        TextField("Amount", text: $amount)
                            .keyboardType(.decimalPad)
                    }
                    .disabled(isSaving)
                    amountSuggestions
                    Picker("Currency", selection: $currencyCode) {
                        // A code read off a receipt that isn't one of the
                        // usual picker choices stays selectable.
                        ForEach(currencyChoices, id: \.self) { code in
                            Text("\(AppCurrency.symbol(forCode: code)) \(code)").tag(code)
                        }
                    }
                    .disabled(isSaving)
                    if currencyCode != homeCode {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Charged (\(homeCode))")
                                Spacer()
                                Text(AppCurrency.symbol(forCode: homeCode))
                                    .foregroundStyle(.secondary)
                                TextField(estimatePlaceholder, text: $chargedAmount)
                                    .keyboardType(.decimalPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 120)
                            }
                            Text(rateCaption)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .disabled(isSaving)
                    }
                    currencySuggestion
                    DatePicker("Receipt Date", selection: $workDate, displayedComponents: .date)
                        .disabled(isSaving)
                    dateSuggestions
                    TextField("Comments", text: $comments, axis: .vertical)
                        .lineLimit(2...4)
                        .disabled(isSaving)
                    Picker("Type", selection: $selectedVendorType) {
                        Text("Unclassified").tag("")
                        ForEach(VendorType.allCases, id: \.rawValue) { type in
                            Text(type.displayName).tag(type.rawValue)
                        }
                        ForEach(customTypes, id: \.self) { custom in
                            Text(custom).tag(custom)
                        }
                        // Actions, not types: their own section (a divider in
                        // the menu) with icons, so they don't read as two more
                        // categories. iOS menus ignore per-item colors and
                        // fonts, so icons + separation are what stand out.
                        Section {
                            Label("Add Custom Type…", systemImage: "plus.circle.fill")
                                .tag(Self.addCustomTypeTag)
                            if !customTypes.isEmpty {
                                Label("Manage Custom Types…", systemImage: "slider.horizontal.3")
                                    .tag(Self.manageCustomTypesTag)
                            }
                        }
                    }
                    .disabled(isSaving)
                    .onChange(of: selectedVendorType) { newValue in
                        // Both are triggers, never real stored values — revert
                        // the picker before acting so an unrelated re-render
                        // doesn't leave it stuck on a sentinel tag.
                        switch newValue {
                        case Self.addCustomTypeTag:
                            selectedVendorType = entry.vendorType
                            showAddCustomType = true
                        case Self.manageCustomTypesTag:
                            selectedVendorType = entry.vendorType
                            showManageCustomTypes = true
                        default:
                            break
                        }
                    }

                    // `entry.timestamp` is the audit-trail record of when this
                    // receipt entered the app — it survives edits untouched
                    // (SubmissionPipeline.updateEntry passes `timestamp:
                    // old.timestamp`) and is exported verbatim as the CSV's
                    // `Scanned_Date` column. Showing it with a DatePicker or
                    // TextField would invite editing it, which would falsify
                    // that record and desync it from the exported CSV — so
                    // it's `LabeledContent`, deliberately not interactive,
                    // and placed last in this section so it doesn't sit
                    // among the fields that actually are editable.
                    // Beside Comments, but labeled apart from it: Comments
                    // goes into the CSV export, the note never leaves the app.
                    TextField("Note to self", text: $note, axis: .vertical)
                        .lineLimit(1...4)
                        .disabled(isSaving)

                    LabeledContent(scanDateLabel, value: entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(.secondary)
                        // `LabeledContent`'s default VoiceOver behavior can
                        // read the label and value as separate elements;
                        // combining them makes this one swipe stop that
                        // speaks as a single "Scanned, Jan 1, 2026 at 3:00 PM"
                        // utterance instead of two disconnected fragments.
                        .accessibilityElement(children: .combine)
                } header: {
                    Text("Details")
                } footer: {
                    if isReadingReceipt {
                        Label("Reading the receipt for suggestions…", systemImage: "text.viewfinder")
                    } else if hasAnySuggestion {
                        Text("Tap a suggestion to use what's printed on the receipt.")
                    }
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        save()
                    } label: {
                        HStack {
                            Spacer()
                            if isSaving {
                                // Replaces "Save Changes" entirely while the
                                // save is in flight, so it needs its own
                                // spoken label.
                                ProgressView().accessibilityLabel("Saving receipt")
                            } else {
                                Text("Save Changes").bold()
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canSave || isSaving)
                }
            }
            .navigationTitle("Edit Receipt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel).disabled(isSaving)
                }
                // Mirrors "Save Changes" at the bottom of the form, which sits
                // below the photo, attachments and every field — a long
                // scroll for the common edit of fixing one amount. Same
                // action and same enablement; both stay, so neither the
                // top nor the bottom of the form is a dead end.
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView().accessibilityLabel("Saving receipt")
                    } else {
                        Button("Save", action: save)
                            .bold()
                            .disabled(!canSave)
                    }
                }
            }
        }
        .task(id: photoVersion) { await readCandidates() }
        .task { await loadSavedPreviews() }
        .sheet(isPresented: $showReprocess) {
            LookAgainSheet(
                entry: entry,
                categoryContext: CategoryStore.shared.description(for: entry.category),
                onDone: { _ in showReprocess = false },
                onUse: fill(with:))
        }
        .onAppear {
            comments = LocalReceiptStore.comments(
                category: entry.category, vendor: entry.vendor, workDate: entry.workDate,
                amount: entry.amount, receiptFilename: entry.receiptLink)
        }
        .onChange(of: message) { newValue in
            showSaveError = newValue != nil
        }
        .alert("Couldn't Save", isPresented: $showSaveError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
        .photosPicker(isPresented: $showPhotoLibrary, selection: $photoPickerItem, matching: .images)
        .photosPicker(isPresented: $showExtraPhotoLibrary, selection: $extraPickerItems, matching: .images)
        .onChange(of: photoPickerItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    applyNewPhoto(data: data, image: image, kind: .image)
                }
            }
        }
        .sheet(isPresented: $showPreview) {
            if !previewURLs.isEmpty {
                ReceiptPreviewSheet(entry: entry, urls: previewURLs)
            }
        }
        // `item:`, not `isPresented:` + a separate optional. With the bool
        // form, tapping a thumbnail set the optional and the bool in the same
        // tick, and SwiftUI would sometimes evaluate this closure before the
        // optional's update had propagated — the `if let` failed and the
        // sheet presented completely blank. `item:` binds the value to the
        // presentation atomically, so that's structurally impossible. Don't
        // "simplify" these back to a bool.
        .sheet(item: $attachmentPreview) { target in
            ReceiptPreviewSheet(entry: entry, urls: [target.url])
        }
        // Same race, worse outcome here: `ImageQuickPreview` carries the only
        // "Done" button, so a blank full-screen cover had no dismiss control
        // at all and stranded the user. `item:` guarantees there's always a
        // view — and therefore always a way out.
        .fullScreenCover(item: $unsavedAttachmentPreview) { target in
            ImageQuickPreview(image: target.image)
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraCaptureView { image in
                showCamera = false
                if let image, let jpeg = image.jpegData(compressionQuality: 0.85) {
                    applyNewPhoto(data: jpeg, image: image, kind: .image)
                }
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showDocumentScanner) {
            DocumentScannerView { image in
                showDocumentScanner = false
                if let image, let jpeg = image.jpegData(compressionQuality: 0.85) {
                    applyNewPhoto(data: jpeg, image: image, kind: .image)
                }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.pdf, .image]) { result in
            guard case .success(let url) = result,
                  url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            guard let data = try? Data(contentsOf: url) else { return }
            if url.pathExtension.lowercased() == "pdf" {
                applyNewPhoto(data: data, image: pdfThumbnail(data), kind: .pdf)
            } else if let image = UIImage(data: data) {
                applyNewPhoto(data: data, image: image, kind: .image)
            }
        }
        .onChange(of: extraPickerItems) { items in
            guard !items.isEmpty else { return }
            Task {
                for item in items {
                    guard let picked = try? await item.loadTransferable(type: Data.self) else { continue }
                    let prepared = await Task.detached(priority: .userInitiated) { () -> (UIImage, Data)? in
                        // Encoded now rather than at Save, so only the
                        // JPEG and a small preview are held meanwhile.
                        guard let jpeg = SubmitImageEncoder.jpeg(from: picked),
                              let thumbnail = AttachmentThumbnail.downsampled(from: jpeg, maxPixelSize: EditPreviewSize.attachment)
                        else { return nil }
                        return (thumbnail, jpeg)
                    }.value
                    if let prepared { newExtraImages.append(prepared) }
                }
                extraPickerItems = []
            }
        }
        .fullScreenCover(isPresented: $showExtraCamera) {
            CameraCaptureView { image in
                showExtraCamera = false
                if let image, let jpeg = image.jpegData(compressionQuality: 0.85),
                   let thumbnail = AttachmentThumbnail.downsampled(from: jpeg, maxPixelSize: EditPreviewSize.attachment) {
                    newExtraImages.append((thumbnail, jpeg))
                }
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showExtraDocumentScanner) {
            DocumentScannerView { image in
                showExtraDocumentScanner = false
                if let image, let jpeg = image.jpegData(compressionQuality: 0.85),
                   let thumbnail = AttachmentThumbnail.downsampled(from: jpeg, maxPixelSize: EditPreviewSize.attachment) {
                    newExtraImages.append((thumbnail, jpeg))
                }
            }
            .ignoresSafeArea()
        }
        .alert("Add Custom Type", isPresented: $showAddCustomType) {
            TextField("e.g. Tiki Bar", text: $newCustomTypeName)
            Button("Cancel", role: .cancel) { newCustomTypeName = "" }
            Button("Add") {
                if let added = CustomVendorTypeStore.add(newCustomTypeName) {
                    customTypes = CustomVendorTypeStore.customTypes
                    selectedVendorType = added
                }
                newCustomTypeName = ""
            }
        } message: {
            Text("Saved for future receipts too — reusable from this same picker.")
        }
        .sheet(isPresented: $showManageCustomTypes, onDismiss: {
            customTypes = CustomVendorTypeStore.customTypes
            // The type just removed might have been this receipt's current
            // selection — fall back to Unclassified rather than keeping a
            // now-nonexistent tag selected.
            if !selectedVendorType.isEmpty, !VendorType.allRawValues.contains(selectedVendorType),
               !customTypes.contains(selectedVendorType) {
                selectedVendorType = ""
            }
        }) {
            NavigationStack {
                CustomVendorTypesView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showManageCustomTypes = false }
                        }
                    }
            }
        }
    }

    @ViewBuilder
    private var photoSection: some View {
        Section("Photo") {
            HStack {
                Spacer()
                if let newPhotoImage {
                    Image(uiImage: newPhotoImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else if deletePhoto {
                    Label("No photo attached", systemImage: "doc.text")
                        .foregroundStyle(.secondary)
                } else if !isPlaceholder && !savedPreviewsLoaded {
                    ProgressView().accessibilityLabel("Loading photo")
                } else if let savedPhotoPreview {
                    // Tappable: the inline photo is capped at 180pt, which
                    // is far too small to actually read a receipt. Opens the
                    // same Quick Look preview (zoom, pan, share) the
                    // Receipts list uses, rather than leaving Edit as the one
                    // screen showing a receipt you can't look at properly.
                    Button {
                        showPreview = true
                    } label: {
                        Image(uiImage: savedPhotoPreview)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 180)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: "magnifyingglass.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white, .black.opacity(0.55))
                                    .padding(6)
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(previewURLs.isEmpty)
                    .accessibilityLabel("View full receipt photo")
                } else if !isPlaceholder {
                    // PDFs have no `savedPhotoPreview`, so this was previously
                    // a dead label — Quick Look handles PDFs, so it opens the
                    // same preview rather than being the one attachment type
                    // with no way to view it.
                    Button {
                        showPreview = true
                    } label: {
                        Label("PDF attached — tap to view", systemImage: "doc.text")
                    }
                    .disabled(previewURLs.isEmpty)
                } else {
                    Label("No photo attached", systemImage: "doc.text")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            Menu {
                Button {
                    showDocumentScanner = true
                } label: {
                    Label("Scan Receipt", systemImage: "doc.text.viewfinder")
                }
                Button {
                    showCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
                Button {
                    showPhotoLibrary = true
                } label: {
                    Label("Choose from Library", systemImage: "photo.on.rectangle")
                }
                Button {
                    showFileImporter = true
                } label: {
                    Label("Choose File", systemImage: "folder")
                }
            } label: {
                Text((isPlaceholder || deletePhoto) ? "Add Photo" : "Replace Photo")
            }
            .disabled(isSaving)
            // Reads the saved photo again; a just-picked replacement isn't
            // saved yet, so there's nothing to re-read until Save.
            if !isPlaceholder && !deletePhoto && newPhotoData == nil {
                Button {
                    showReprocess = true
                } label: {
                    Label("Re-process", systemImage: "text.viewfinder")
                        .foregroundStyle(Theme.lookAgain)
                }
                .disabled(isSaving)
            }
            if !isPlaceholder && !deletePhoto {
                Button(role: .destructive) {
                    showDeletePhotoConfirm = true
                } label: {
                    Text("Delete Photo")
                }
                .disabled(isSaving)
            }
        }
        .alert("Delete this photo?", isPresented: $showDeletePhotoConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                deletePhoto = true
                photoPickerItem = nil
                newPhotoData = nil
                newPhotoImage = nil
                candidates = nil
            }
        } message: {
            Text("The vendor, date, and amount are kept — only the photo is removed. Takes effect once you save.")
        }
    }

    @ViewBuilder
    private var attachmentsSection: some View {
        Section {
            attachmentsStrip
            Menu {
                Button {
                    showExtraDocumentScanner = true
                } label: {
                    Label("Scan Receipt", systemImage: "doc.text.viewfinder")
                }
                Button {
                    showExtraCamera = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
                Button {
                    showExtraPhotoLibrary = true
                } label: {
                    Label("Choose from Library", systemImage: "photo.on.rectangle")
                }
            } label: {
                Text("Add Photos")
            }
            .disabled(isSaving)
        } header: {
            Text("Attachments")
        } footer: {
            Text("Extra pages or supporting photos for this receipt — shown when you preview it, not read for the receipt's details.")
        }
    }

    @ViewBuilder
    private var attachmentsStrip: some View {
        if !remainingExtraFiles.isEmpty || !newExtraImages.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(remainingExtraFiles, id: \.self) { filename in
                        attachmentThumbnail(savedExtraPreviews[filename], onTap: {
                            guard let url = LocalReceiptStore.existingFileURL(
                                category: entry.category, filename: filename) else { return }
                            attachmentPreview = AttachmentPreviewTarget(url: url)
                        }, onRemove: {
                            remainingExtraFiles.removeAll { $0 == filename }
                        })
                    }
                    ForEach(newExtraImages.indices, id: \.self) { index in
                        attachmentThumbnail(newExtraImages[index].thumbnail, onTap: {
                            let added = newExtraImages[index]
                            unsavedAttachmentPreview = UnsavedAttachmentPreviewTarget(
                                image: UIImage(data: added.data) ?? added.thumbnail)
                        }, onRemove: {
                            newExtraImages.remove(at: index)
                        })
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private func attachmentThumbnail(
        _ image: UIImage?, onTap: @escaping () -> Void, onRemove: @escaping () -> Void
    ) -> some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onTap) {
                Group {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Color.gray.opacity(0.2)
                    }
                }
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View attachment")
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.white, .black.opacity(0.6))
            }
            .offset(x: 6, y: -6)
            .disabled(isSaving)
            .accessibilityLabel("Remove attachment")
        }
    }

    /// Reads the saved photo and attachments once, off the main thread,
    /// straight from disk at preview size. A PDF comes back nil, which
    /// shows the "PDF attached" row as before.
    private func loadSavedPreviews() async {
        let category = entry.category
        let photoName = isPlaceholder ? nil : entry.receiptLink
        let extraNames = entry.extraFiles
        let loaded = await Task.detached(priority: .userInitiated) { () -> (UIImage?, [String: UIImage]) in
            func preview(_ name: String, _ pixels: CGFloat) -> UIImage? {
                guard let url = LocalReceiptStore.existingFileURL(category: category, filename: name) else { return nil }
                return AttachmentThumbnail.downsampled(fileURL: url, maxPixelSize: pixels)
            }
            let photo = photoName.flatMap { preview($0, EditPreviewSize.photo) }
            var extras: [String: UIImage] = [:]
            for name in extraNames { extras[name] = preview(name, EditPreviewSize.attachment) }
            return (photo, extras)
        }.value
        savedPhotoPreview = loaded.0
        savedExtraPreviews = loaded.1
        savedPreviewsLoaded = true
    }

    /// Shared by every capture source (scan, camera, library, file) so
    /// picking a replacement always supersedes a pending deletion and the
    /// kind (image vs. PDF) is tracked correctly through to `save()`.
    private func applyNewPhoto(data: Data, image: UIImage?, kind: ReceiptKind) {
        deletePhoto = false
        newPhotoData = data
        // A small preview for the inline photo, not the full-size image.
        newPhotoImage = kind == .image
            ? (AttachmentThumbnail.downsampled(from: data, maxPixelSize: EditPreviewSize.photo) ?? image)
            : image
        newPhotoKind = kind
        photoVersion += 1
    }

    /// Puts Re-process's chosen values into the form, unsaved.
    private func fill(with changes: [LookAgainProposal.Change]) {
        for change in changes {
            switch change.field {
            case .vendor: vendor = change.new
            case .amount: amount = change.new
            case .date: workDate = Self.parseWorkDate(change.new)
            case .currency: currencyCode = change.new
            case .type: selectedVendorType = change.new
            }
        }
    }

    // MARK: - Suggestions from the receipt

    private func readCandidates() async {
        isReadingReceipt = true
        defer { isReadingReceipt = false }
        if let newPhotoData {
            candidates = await ReceiptFieldCandidates.read(data: newPhotoData, isPDF: newPhotoKind == .pdf)
        } else if !isPlaceholder, !deletePhoto,
                  let url = LocalReceiptStore.existingFileURL(category: entry.category, filename: entry.receiptLink) {
            candidates = await ReceiptFieldCandidates.read(fileURL: url)
        } else {
            candidates = nil
        }
    }

    private var amountChoices: [ReceiptFieldCandidates.Amount] {
        guard let amounts = candidates?.amounts else { return [] }
        let current = DuplicateDetectionService.amountValue(amount)
        // Only when the field disagrees with the receipt's best reading —
        // a correct amount gets no row of alternatives under it.
        guard let best = amounts.first, Double(best.value) != current else { return [] }
        return amounts
    }

    private var vendorChoices: [String] {
        let current = vendor.trimmingCharacters(in: .whitespaces)
        let options = (candidates?.vendors ?? []).filter { !$0.isEmpty }
        guard let best = options.first, best.caseInsensitiveCompare(current) != .orderedSame else { return [] }
        return options
    }

    private var dateChoices: [String] {
        let current = Self.workDateString(workDate)
        let options = candidates?.dates ?? []
        // Any printed date is a fine answer; offer them only when the
        // field holds none of them.
        guard !options.isEmpty, !options.contains(current) else { return [] }
        return options
    }

    private var printedCurrency: String? {
        guard let printed = candidates?.currency, printed != currencyCode else { return nil }
        return printed
    }

    private var hasAnySuggestion: Bool {
        !amountChoices.isEmpty || !vendorChoices.isEmpty || !dateChoices.isEmpty || printedCurrency != nil
    }

    @ViewBuilder
    private var vendorSuggestions: some View {
        if !vendorChoices.isEmpty {
            SuggestionChips(items: vendorChoices.map { name in
                .init(id: name, title: name, detail: nil,
                      isCurrent: name.caseInsensitiveCompare(vendor.trimmingCharacters(in: .whitespaces)) == .orderedSame,
                      accessibilityLabel: "Use vendor \(name)")
            }) { vendor = $0 }
            .disabled(isSaving)
        }
    }

    @ViewBuilder
    private var amountSuggestions: some View {
        if !amountChoices.isEmpty {
            let symbol = AppCurrency.symbol(forCode: candidates?.currency ?? currencyCode)
            let current = DuplicateDetectionService.amountValue(amount)
            SuggestionChips(items: amountChoices.map { option in
                .init(id: option.value, title: "\(symbol)\(option.value)",
                      detail: option.label.isEmpty ? nil : option.label,
                      isCurrent: Double(option.value) == current,
                      accessibilityLabel: "Use amount \(option.value)\(option.label.isEmpty ? "" : ", \(option.label)")")
            }) { amount = $0 }
            .disabled(isSaving)
        }
    }

    @ViewBuilder
    private var currencySuggestion: some View {
        if let printed = printedCurrency {
            Button {
                currencyCode = printed
            } label: {
                Label("Receipt shows \(AppCurrency.symbol(forCode: printed)) (\(printed)) — use it",
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline)
            }
            .disabled(isSaving)
        }
    }

    @ViewBuilder
    private var dateSuggestions: some View {
        if !dateChoices.isEmpty {
            let current = Self.workDateString(workDate)
            SuggestionChips(items: dateChoices.map { day in
                let shown = Self.parseWorkDate(day).formatted(date: .abbreviated, time: .omitted)
                return .init(id: day, title: shown, detail: nil, isCurrent: day == current,
                             accessibilityLabel: "Use date \(shown)")
            }) { workDate = Self.parseWorkDate($0) }
            .disabled(isSaving)
        }
    }

    private static func workDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func save() {
        guard !selectedCategory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "Please pick a category before saving."
            return
        }

        let normalizedAmount = DuplicateDetectionService.amountValue(amount)
            .map { String($0) } ?? amount

        var newPhoto: (data: Data, kind: ReceiptKind)?
        if let newPhotoData {
            if newPhotoKind == .pdf {
                newPhoto = (newPhotoData, .pdf)
            } else if let jpeg = SubmitImageEncoder.jpeg(from: newPhotoData) {
                newPhoto = (jpeg, .image)
            }
        }

        message = nil
        isSaving = true

        // Already JPEG-encoded when added (see `newExtraImages`).
        let newExtraPhotos: [(data: Data, kind: ReceiptKind)] = newExtraImages.map { ($0.data, .image) }
        let removedExtras = entry.extraFiles.filter { !remainingExtraFiles.contains($0) }

        Task {
            do {
                _ = try SubmissionPipeline.updateEntry(
                    old: entry,
                    newCategory: selectedCategory,
                    newVendor: vendor.trimmingCharacters(in: .whitespacesAndNewlines),
                    newWorkDate: LocalReceiptStore.dateString(workDate),
                    newAmount: normalizedAmount,
                    newComments: comments.trimmingCharacters(in: .whitespacesAndNewlines),
                    newVendorType: selectedVendorType,
                    newNote: note.trimmingCharacters(in: .whitespacesAndNewlines),
                    newCurrencyCode: currencyCode,
                    newConvertedAmount: chargedAmountForSave,
                    newPhoto: newPhoto,
                    deletePhoto: deletePhoto,
                    newExtraPhotos: newExtraPhotos,
                    removedExtraFiles: removedExtras)
                LocalReceiptStore.drainSpoolIntoDocuments()
                onComplete()
            } catch {
                message = error.localizedDescription
                isSaving = false
            }
        }
    }

    private static func parseWorkDate(_ raw: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = AppConstants.sheetDateFormat
        return formatter.date(from: raw) ?? Date()
    }
}

/// Preview sizes for Edit Receipt, in pixels. The inline photo is at most
/// 180pt tall and the screen's width, so 1200 stays sharp at 3x; the
/// attachment squares are 72pt.
private enum EditPreviewSize {
    static let photo: CGFloat = 1200
    static let attachment: CGFloat = 300
}

/// `URL` isn't `Identifiable`, so it can't drive `.sheet(item:)` directly —
/// this wraps it. The fresh `id` per tap is deliberate: re-tapping the same
/// attachment is a new presentation, not a no-op.
private struct AttachmentPreviewTarget: Identifiable {
    let id = UUID()
    let url: URL
}

/// Same wrapping, for the in-memory (unsaved) attachment case — `UIImage`
/// isn't `Identifiable` either.
private struct UnsavedAttachmentPreviewTarget: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// Viewer for an attachment that's only in memory (just captured/picked, not
/// yet saved to disk) — Quick Look needs a real file URL, which this doesn't
/// have yet, so this stands in. It now zooms and pans like Quick Look does,
/// reusing `ZoomableImageView` from the bill photo viewer, since the whole
/// reason someone opens an attachment is to read small print on it; it still
/// has no share/markup, but zoom was the one piece of that gap worth closing.
private struct ImageQuickPreview: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Color.black
                .ignoresSafeArea()
                .overlay {
                    ZoomableImageView(image: image)
                        .ignoresSafeArea()
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}


/// A row of one-tap choices under a field — what the receipt itself shows.
/// The value already in the field is marked rather than hidden, so the
/// row doesn't jump around as the user taps.
private struct SuggestionChips: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        let detail: String?
        let isCurrent: Bool
        let accessibilityLabel: String
    }

    let items: [Item]
    let onPick: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    Button {
                        onPick(item.id)
                    } label: {
                        HStack(spacing: 4) {
                            if item.isCurrent {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                            }
                            Text(item.title)
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundStyle(item.isCurrent ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .foregroundStyle(item.isCurrent ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                        .background(
                            Capsule().fill(item.isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.tint.opacity(0.12)))
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.accessibilityLabel)
                    .accessibilityAddTraits(item.isCurrent ? .isSelected : [])
                }
            }
            .padding(.vertical, 2)
        }
        .listRowSeparator(.hidden, edges: .top)
    }
}
