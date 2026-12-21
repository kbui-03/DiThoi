import SwiftUI
import MapKit

/// A moment, to look at. Tapping one used to open the editor, so the only way
/// to see a photograph at any size was to be about to change it.
///
/// Laid out like a page of the book: the photograph as wide as it goes, the
/// line, then where it was. "Edit" is in the corner, and only where the moment
/// can be edited: the shelf opens this too.
struct MomentReadView: View {
    @EnvironmentObject private var store: TripStore
    @Environment(\.isReadOnly) private var isReadOnly
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Moment?

    let moment: Moment
    /// Handed the moment that was just deleted from the editor, so the screen
    /// underneath can offer it back.
    var onDelete: ((Moment) -> Void)?

    /// Read back from the store, so an edit made from here shows when the
    /// editor closes.
    private var current: Moment { store.moments.first { $0.id == moment.id } ?? moment }

    private var canEdit: Bool { !isReadOnly && store.isLive && !store.isObserver }

    var body: some View {
        let shown = current
        VStack(spacing: 0) {
            header(shown)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if shown.photoID != nil {
                        JournalPhoto(photoID: shown.photoID)
                            .accessibilityLabel("The photograph")
                            .padding(.bottom, Space.s4)
                    }

                    if !shown.note.isEmpty {
                        Text(shown.note)
                            .font(Typeface.heading(shown.photoID == nil ? 30 : 23))
                            .tracking(-0.23)
                            .lineSpacing(5)
                            .foregroundStyle(Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, shown.photoID == nil ? Space.s3 : 0)
                    } else if shown.isUnfinished {
                        Aside(text: "Kept in one tap, and never written up.", size: 15)
                            .padding(.top, Space.s3)
                    }

                    SectionRule(top: Space.s4, bottom: Space.s2)

                    place(shown)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.gutter)
                .padding(.top, Space.s2)
                .padding(.bottom, Space.s6)
            }
        }
        .background(Palette.bg)
        .sheet(item: $editing) { moment in
            MomentComposerView(editing: moment) { gone in
                // Both sheets go: there is nothing left here to read.
                onDelete?(gone)
                dismiss()
            }
        }
    }

    private func header(_ shown: Moment) -> some View {
        // Three words on one line, until the type is too big for them.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 0))
        return layout {
            Mono(dayLine(shown), size: 10.5)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .firstTextBaseline, spacing: typeSize.isAccessibilitySize ? Space.s8 : Space.s4) {
                if canEdit {
                    verb("edit") { editing = shown }
                }
                verb("close") { dismiss() }
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, Space.gutter)
        .padding(.top, Space.s2)
    }

    private func verb(_ word: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Mono(word, size: 10.5, color: Palette.a700)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func dayLine(_ shown: Moment) -> String {
        let date = shown.capturedAt.dayMonth
        return shown.isBeforeDeparture ? "Before we left · \(date)" : "Day \(shown.dayNumber) · \(date)"
    }

    @ViewBuilder
    private func place(_ shown: Moment) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if let place = shown.place { Mono(place, size: 10) }
            Spacer(minLength: Space.s2)
            Mono(shown.capturedAt.text("HH:mm"), size: 10)
        }
        .padding(.bottom, Space.s2)

        if shown.hasLocation {
            MomentMap(moment: shown)
                .frame(height: 150)
                .photoMount()
        } else {
            Aside(text: "Kept without a position, so it isn't on the map.", size: 12.5)
        }
    }
}

/// Where one moment was. No gestures: the trail's own map is the one to
/// explore, and this is a picture of a spot.
private struct MomentMap: View {
    let moment: Moment

    private var spot: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: moment.latitude, longitude: moment.longitude)
    }

    var body: some View {
        // `position:`, not `initialPosition:`: with no gestures nothing else
        // could move the camera if the moment under it changed (§4.4).
        Map(position: .constant(.region(MKCoordinateRegion(
            center: spot, span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03))))) {
            Annotation("", coordinate: spot) {
                Rectangle()
                    .fill(Palette.bg)
                    .overlay(Rectangle().strokeBorder(Palette.n800, lineWidth: 1.5))
                    .frame(width: 10, height: 10)
                    .rotationEffect(.degrees(45))
            }
            .annotationTitles(.hidden)
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        .mapControlVisibility(.hidden)
        .allowsHitTesting(false)
        .accessibilityLabel(moment.place.map { "A map of where it was, in \($0)" } ?? "A map of where it was")
    }
}
