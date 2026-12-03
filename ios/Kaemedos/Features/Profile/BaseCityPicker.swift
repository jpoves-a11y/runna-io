import CoreLocation
import SwiftUI

/// Change the base city: where you are now (GPS, any time) or a city looked up by name (once every 30
/// days). Each club belongs to a city: moving to another one leaves the club, in the same step and
/// asked first (not during a competition; a leader with members passes the leadership first).
struct BaseCityPickerSheet: View {
    let current: String?
    /// Until when a city chosen by hand can't change (nil: it can now)
    let manualLockedUntil: Date?

    @Environment(\.dismiss) private var dismiss
    @State private var locator = BaseCityLocator()
    @State private var query = ""
    @State private var results: [DetectedCity] = []
    @State private var isSearching = false
    @State private var confirm: DetectedCity?
    /// A city other than the club's: "leave the club and move?"
    @State private var confirmLeaving: DetectedCity?
    @State private var errorMessage: String?
    @State private var club = ClubModel.shared

    var body: some View {
        NavigationStack {
            List {
                if let current {
                    Section {
                        Label(current, systemImage: "mappin.and.ellipse")
                    } header: {
                        Text("Ahora")
                    }
                }
                if let clubCity = club.club?.city, let clubName = club.club?.name {
                    Section {
                        Label("Estás en \(clubName), un club de \(clubCity). Si cambias a otra ciudad, dejarás el club (te lo preguntaremos antes).", systemImage: "shield.lefthalf.filled")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button {
                        Task { await useCurrentLocation() }
                    } label: {
                        HStack {
                            Label("Usar mi ubicación actual", systemImage: "location.fill")
                            Spacer()
                            if locator.phase == .locating || locator.phase == .saving { ProgressView() }
                        }
                    }
                    .disabled(locator.isBusy)
                } footer: {
                    Text("Con tu ubicación puedes cambiarla siempre que quieras (por ejemplo, si te has mudado).")
                }
                Section {
                    TextField("Busca tu ciudad", text: $query)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { Task { await search() } }
                    if isSearching {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(results, id: \.self) { city in
                        Button {
                            propose(city)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(city.city)
                                    .foregroundStyle(Color.primary)
                                Text(city.countryName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(manualLockedUntil != nil)
                    }
                } header: {
                    Text("Elegir a mano")
                } footer: {
                    if let until = manualLockedUntil {
                        Text("Una ciudad elegida a mano solo se puede cambiar una vez cada 30 días: podrás volver a hacerlo el \(until.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "es_ES")))). Con tu ubicación actual, cuando quieras.")
                    } else {
                        Text("A mano solo puedes cambiarla una vez cada 30 días.")
                    }
                }
            }
            .navigationTitle("Ciudad base")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .task(id: query) {
                // Looks it up as you type (after a short pause)
                guard query.trimmingCharacters(in: .whitespaces).count >= 3 else {
                    results = []
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                await search()
            }
            .km2Confirm(
                item: $confirm,
                title: { "¿Tu ciudad base es \($0.city) (\($0.countryName))?" },
                message: { _ in "La usaremos para los rankings de tu país y tu ciudad, los clubes que puedes unirte y los cofres." },
                destructive: false
            ) { city in
                Task { await save(city) }
            }
            .km2Confirm(
                item: $confirmLeaving,
                title: { "¿Salir de \(club.club?.name ?? "tu club") y cambiar a \($0.city)?" },
                message: { _ in leavingMessage }
            ) { city in
                Task { await save(city, leaveClub: true) }
            }
            .errorAlert($errorMessage)
        }
    }

    private func useCurrentLocation() async {
        await locator.locate()
        switch locator.phase {
        case .confirm(let city):
            locator.reset()
            propose(city)
        case .denied:
            errorMessage = BaseCityLocator.deniedMessage
            locator.reset()
        case .failed(let message):
            errorMessage = message
            locator.reset()
        default:
            break
        }
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 3 else { return }
        isSearching = true
        defer { isSearching = false }
        let placemarks = (try? await CLGeocoder().geocodeAddressString(text, in: nil, preferredLocale: Locale(identifier: "es_ES"))) ?? []
        var seen: Set<String> = []
        results = placemarks.compactMap { placemark -> DetectedCity? in
            guard let city = placemark.locality ?? placemark.subAdministrativeArea,
                  let code = placemark.isoCountryCode,
                  let location = placemark.location else { return nil }
            let key = "\(city.lowercased())|\(code)"
            guard seen.insert(key).inserted else { return nil }
            return DetectedCity(
                city: city, countryCode: code, countryName: placemark.country ?? code,
                latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                fromGPS: false
            )
        }
    }

    /// The city of my club, or another one (then leaving the club is part of the question).
    private func propose(_ city: DetectedCity) {
        if let clubCity = club.club?.city, !Self.same(city.city, clubCity) || (club.club?.countryCode.map { $0.uppercased() != city.countryCode.uppercased() } ?? false) {
            confirmLeaving = city
        } else {
            confirm = city
        }
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespaces).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            == b.trimmingCharacters(in: .whitespaces).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private var leavingMessage: String {
        let alone = (club.detail?.members.count ?? 0) <= 1
        let leaving = alone ? "Eres su único miembro: el club se borrará." : "Dejarás el club; sus compañeros verán en el chat que te has mudado."
        return "Cada club es de una ciudad. \(leaving) Conservas tus poderes, tus premios y tu mapa global, y en tu nueva ciudad podrás unirte a otro club o crear uno."
    }

    private func save(_ city: DetectedCity, leaveClub: Bool = false) async {
        if await locator.save(city, leaveClub: leaveClub) {
            dismiss()
        } else if case .failed(let message) = locator.phase {
            errorMessage = message
            locator.reset()
        }
    }
}
