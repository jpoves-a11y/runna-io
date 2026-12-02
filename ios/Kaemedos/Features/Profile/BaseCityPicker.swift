import CoreLocation
import SwiftUI

/// Change the base city: where you are now (GPS, any time) or a city looked up by name (once every 30
/// days). A club member can only pick their club's city: they leave the club first to move.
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
                        Label("Estás en \(clubName), un club de \(clubCity). Para cambiar a otra ciudad, sal antes del club.", systemImage: "shield.lefthalf.filled")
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
                            confirm = city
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
            .errorAlert($errorMessage)
        }
    }

    private func useCurrentLocation() async {
        await locator.locate()
        switch locator.phase {
        case .confirm(let city):
            confirm = city
            locator.reset()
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

    private func save(_ city: DetectedCity) async {
        if await locator.save(city) {
            dismiss()
        } else if case .failed(let message) = locator.phase {
            errorMessage = message
            locator.reset()
        }
    }
}
