import SwiftUI
import MapKit

/// Where a stop is, when the city list doesn't know: a camp, a village under
/// 15,000 people. The map moves under a fixed cross, and "It's here" keeps the
/// spot under it.
///
/// A full-screen cover, never a sheet: dragging a map inside one is a fight
/// with the gesture that closes it. The line under the map is worked out from
/// the bundled list, so there is something to go by with no signal and no
/// tiles.
struct PlaceStopView: View {
    @EnvironmentObject private var store: TripStore
    @Environment(\.dismiss) private var dismiss

    let name: String
    let country: String
    /// The stop, when it has been made. What the map opens beside.
    var segmentID: UUID?
    /// Where it was placed before, when it is being moved.
    var current: CityPositions.Position?
    let onPlace: (CityPositions.Position) -> Void

    @State private var camera: MapCameraPosition = .automatic
    @State private var opened: CityPositions.Position?
    @State private var centre: CityPositions.Position?
    /// Said when the map comes to rest: it walks the country's whole list,
    /// which is not a thing to do sixty times a second.
    @State private var townLine: String?
    @State private var loaded = false

    /// The map opens on a place that is somewhere else, so until it has been
    /// moved the cross is on an answer nobody gave.
    private var hasMoved: Bool {
        guard let centre else { return false }
        guard let opened else { return false }
        return Geo.kilometres(opened.latitude, opened.longitude, centre.latitude, centre.longitude) > 0.3
    }

    private var others: [Stamp] {
        store.orderedStamps.filter { $0.hasLocation && !$0.skipped && $0.city != name }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Where is \(name)", trailing: "Cancel") { dismiss() }

            Map(position: $camera) {
                // The stops that do have a place, to steer by.
                ForEach(others) { stamp in
                    Annotation(stamp.city, coordinate: CLLocationCoordinate2D(latitude: stamp.latitude,
                                                                             longitude: stamp.longitude)) {
                        Circle()
                            .fill(stamp.earned ? Palette.accent : Palette.bg)
                            .overlay(Circle().strokeBorder(Palette.accent, lineWidth: 1.5))
                            .frame(width: 9, height: 9)
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .mapControls { MapScaleView() }
            // Followed all the way, not only at rest: "It's here" tapped while
            // the map is still gliding has to mean what is under the cross.
            .onMapCameraChange(frequency: .continuous) { context in
                if opened != nil { centre = Self.middle(of: context) }
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                let settled = Self.middle(of: context)
                // The first settle is the map arriving where it was sent, which
                // is never exactly the point it was given.
                if opened == nil { opened = settled }
                centre = settled
                townLine = store.nearestTownLine(to: settled, inCountry: country)
            }
            .overlay { Cross().allowsHitTesting(false).accessibilityHidden(true) }
            .overlay(alignment: .top) { Rule() }
            .overlay(alignment: .bottom) { Rule() }
            .accessibilityLabel("A map. Move it until \(name) is in the middle.")

            VStack(alignment: .leading, spacing: 0) {
                if hasMoved, let centre {
                    Mono(centre.said, size: 10, color: Palette.a700)
                    Aside(text: [townLine, "Near enough is fine."].compactMap { $0 }.joined(separator: " "),
                          size: 12.5)
                        .padding(.top, 4)
                } else {
                    Mono(current == nil ? "not on the map yet" : "on the map", size: 10)
                    Aside(text: "Move the map until \(name) is under the cross.", size: 12.5)
                        .padding(.top, 4)
                }

                OutlineButton(title: "It's here") {
                    if let centre { onPlace(centre) }
                    dismiss()
                }
                .disabled(!hasMoved)
                .opacity(hasMoved ? 1 : 0.45)
                .padding(.top, Space.s3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.gutter)
            .padding(.vertical, Space.s3)
        }
        .background(Palette.bg.ignoresSafeArea())
        .onAppear(perform: open)
    }

    private static func middle(of context: MapCameraUpdateContext) -> CityPositions.Position {
        CityPositions.Position(latitude: context.region.center.latitude,
                               longitude: context.region.center.longitude)
    }

    private func open() {
        guard !loaded else { return }
        loaded = true
        let start: (CityPositions.Position, Double)?
        if let current {
            start = (current, 0.3)
        } else {
            start = store.placingStart(inCountry: country, segmentID: segmentID)
                .map { ($0.position, $0.isNearby ? 1.6 : 8) }
        }
        guard let (position, span) = start else {
            // A country the list doesn't know. The world, not a guess.
            camera = .region(MKCoordinateRegion(.world))
            return
        }
        camera = .region(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: position.latitude, longitude: position.longitude),
            span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span)))
    }
}

/// The cross the map moves under, with the dashed ring a stamp ahead draws.
private struct Cross: View {
    var body: some View {
        ZStack {
            ForEach(0..<4) { arm in
                Rectangle()
                    .fill(Palette.n900)
                    .frame(width: 1.5, height: 18)
                    .offset(y: -18)
                    .rotationEffect(.degrees(Double(arm) * 90))
            }
            Circle()
                .strokeBorder(Palette.a700, style: StrokeStyle(lineWidth: 1.5, dash: [2.5, 2.5]))
                .frame(width: 12, height: 12)
        }
    }
}

extension CityPositions.Position {
    /// "20.06 N, 99.36 E".
    var said: String {
        let lat = Formatting.decimal(abs(latitude), places: 2, grouping: false)
        let lon = Formatting.decimal(abs(longitude), places: 2, grouping: false)
        return "\(lat) \(latitude < 0 ? "S" : "N"), \(lon) \(longitude < 0 ? "W" : "E")"
    }
}
