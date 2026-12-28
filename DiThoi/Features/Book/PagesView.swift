import SwiftUI

/// Every page written on a trip that makes no book, to read and nothing else.
///
/// The shelf opens it where printed books were switched off. Its "The book"
/// row led to the empty preview, and there was no other way back to the pages.
/// No preview and no print file here: the switch is still off. Front to back,
/// because a finished trip is read from its first night.
struct PagesView: View {
    @EnvironmentObject private var store: TripStore

    var body: some View {
        Screen {
            Mono("Your pages", size: 10.5)

            Display(text: "\(Formatting.spelledCount(store.nightsWritten, "night"))\nwritten", size: 38)
                .padding(.top, 8)

            // Lazy: two months of pages is two months of full-size photographs.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(store.pagesByCountry) { run in
                    if let country = run.country {
                        Mono(country, size: 9.5, trackingRatio: 0.14, color: Palette.a700)
                            .padding(.top, Space.s6)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ForEach(run.pages) { page in
                        SectionRule(top: Space.s3, bottom: Space.s3)
                        night(page)
                    }
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func night(_ page: JournalEntry) -> some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            Mono(heading(page), size: 10)

            if let photo = page.photoID {
                JournalPhoto(photoID: photo)
                    .accessibilityLabel("The photograph")
            }
            if !page.extraPhotoIDs.isEmpty {
                HStack(spacing: Space.s2) {
                    ForEach(page.extraPhotoIDs, id: \.self) { id in
                        JournalPhoto(photoID: id)
                            .accessibilityLabel("Another photograph")
                    }
                }
            }
            if !page.line.isEmpty {
                Text(page.line)
                    .font(Typeface.heading(21, .semibold))
                    .lineSpacing(4)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !page.note.isEmpty {
                Text(page.note)
                    .font(Typeface.body(13))
                    .lineSpacing(5)
                    .foregroundStyle(Palette.n700)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !page.tags.isEmpty {
                Mono(page.tags.joined(separator: " · "), size: 9.5, trackingRatio: 0.1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Dated from the day of the trip, never `page.date`, which is an instant
    /// (§3.2).
    private func heading(_ page: JournalEntry) -> String {
        ["Day \(page.dayNumber)", store.date(forDay: page.dayNumber).dayMonth, store.city(of: page)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
