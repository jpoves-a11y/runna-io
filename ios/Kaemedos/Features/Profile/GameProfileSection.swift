import SwiftUI
import CoreLocation

/// Profile section of the game: global map, home city (country / city rankings), streak and title.
struct GameProfileSection: View {
    @State private var season = SeasonStore.shared
    @State private var detected: DetectedCity?
    @State private var errorMessage: String?
    @State private var showInventory = false
    @State private var locator = BaseCityLocator()
    @State private var showCityPicker = false

    private var isLocating: Bool { locator.isBusy }

    var body: some View {
        Section {
            // Sheets, dialogs and the load hang from this first row only: put on the Section, a List
            // gives every row its own copy, and the copies fight over the same sheet (it opened and
            // closed at once)
            globalRow
                .task { await season.load(force: false) }
                .sheet(isPresented: $showInventory, onDismiss: { Task { await season.load(force: true) } }) {
                    InventorySheet()
                }
                .sheet(isPresented: $showCityPicker, onDismiss: { Task { await season.load(force: true) } }) {
                    BaseCityPickerSheet(
                        current: season.globalMe.map(cityText),
                        manualLockedUntil: APIDate.parse(season.globalMe?.canChangeLocationAt)
                    )
                }
                .km2Confirm(
                    item: $detected,
                    title: { "¿Tu ciudad base es \($0.city) (\($0.countryName))?" },
                    message: { _ in "La usaremos para los rankings de tu país y tu ciudad y para los cofres de los clubes." },
                    destructive: false
                ) { save($0) }
                .errorAlert($errorMessage)
            if let me = season.globalMe {
                if me.monthArea > 0 {
                    HStack {
                        SocialSettingsLabel(title: "Este mes", systemImage: "calendar")
                        Spacer()
                        Text(monthText(me))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Button {
                    // Nothing chosen yet: straight to the GPS; else the picker (GPS or by name)
                    if me.city == nil { locate() } else { showCityPicker = true }
                } label: {
                    HStack {
                        SocialSettingsLabel(title: "Ciudad base", systemImage: "mappin.and.ellipse")
                        Spacer()
                        if isLocating {
                            ProgressView()
                        } else {
                            Text(cityText(me))
                                .font(.subheadline)
                                .foregroundStyle(me.city == nil ? Color.brand : Color.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .disabled(isLocating)
                if me.streakDays > 0 {
                    HStack {
                        SocialSettingsLabel(title: "Racha", systemImage: "flame")
                        Spacer()
                        Text(me.streakDays == 1 ? "1 día" : "\(me.streakDays) días seguidos")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    showInventory = true
                } label: {
                    HStack {
                        SocialSettingsLabel(title: "Poderes y título", systemImage: "bag")
                        Spacer()
                        Text(GameTitle.name(me.title) ?? "Sin título")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            SocialSectionHeader(title: "Juego")
        } footer: {
            Text("Tu ciudad base decide los rankings de país y ciudad. Con tu ubicación actual puedes cambiarla cuando quieras; eligiéndola a mano, una vez cada 30 días. Nadie ve dónde vives: los rankings solo muestran el área total.")
        }
        .listRowBackground(Color.surface)
    }

    /// Global map: area and world rank (a spinner until it loads). Always there.
    private var globalRow: some View {
        HStack {
            SocialSettingsLabel(title: "Mapa global", systemImage: "globe.europe.africa")
            Spacer()
            if let me = season.globalMe {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(Format.area(me.area))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                    if let rank = me.worldRank {
                        Text("Puesto \(rank) del mundo")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                ProgressView()
            }
        }
    }

    private func monthText(_ me: GlobalMe) -> String {
        let area = Format.area(me.monthArea)
        guard let rank = me.monthRank else { return area }
        return "\(area) · \(rank)º"
    }

    private func cityText(_ me: GlobalMe) -> String {
        guard let city = me.city else { return "Elegir" }
        guard let country = me.countryName else { return city }
        return "\(city), \(country)"
    }

    private func locate() {
        Task {
            await locator.locate()
            switch locator.phase {
            case .confirm(let city):
                detected = city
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
    }

    private func save(_ city: DetectedCity) {
        Task {
            if !(await locator.save(city)), case .failed(let message) = locator.phase {
                errorMessage = message
                locator.reset()
            }
        }
    }
}

/// Finds the user's city with one location fix and saves it as their base city (Perfil → Juego, and
/// the "Completa tu perfil" step of the tour).
@MainActor
@Observable
final class BaseCityLocator {
    enum Phase: Equatable {
        case idle
        case locating
        /// Found: waiting for the user to confirm it.
        case confirm(DetectedCity)
        case saving
        /// No permission to use the location.
        case denied
        case failed(String)
    }

    static let deniedMessage = "KM2 no tiene permiso para usar tu ubicación. Actívalo en Ajustes."

    private(set) var phase: Phase = .idle
    private var finder: OneShotLocation?

    var isBusy: Bool { phase == .locating || phase == .saving }

    /// Location permission refused (or restricted by parental controls).
    static var isDenied: Bool {
        let status = CLLocationManager().authorizationStatus
        return status == .denied || status == .restricted
    }

    func reset() {
        phase = .idle
    }

    func locate() async {
        guard !isBusy else { return }
        if Self.isDenied {
            phase = .denied
            return
        }
        phase = .locating
        do {
            let finder = OneShotLocation()
            self.finder = finder
            let location = try await finder.current()
            self.finder = nil
            let placemarks = try await CLGeocoder().reverseGeocodeLocation(location, preferredLocale: Locale(identifier: "es_ES"))
            guard let placemark = placemarks.first,
                  let city = placemark.locality ?? placemark.subAdministrativeArea,
                  let code = placemark.isoCountryCode else {
                phase = .failed("No hemos podido saber en qué ciudad estás. Inténtalo con mejor cobertura.")
                return
            }
            phase = .confirm(DetectedCity(
                city: city,
                countryCode: code,
                countryName: placemark.country ?? code,
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude
            ))
        } catch let error as OneShotLocation.Failure {
            finder = nil
            phase = Self.isDenied ? .denied : .failed(error.message)
        } catch {
            finder = nil
            phase = Self.isDenied ? .denied : .failed("No hemos podido obtener tu ubicación. \(error.localizedDescription)")
        }
    }

    /// Saves it as the base city. false (and `.failed`) if it couldn't.
    @discardableResult
    func save(_ city: DetectedCity, leaveClub: Bool = false) async -> Bool {
        phase = .saving
        do {
            try await APIClient.shared.send("PATCH", "/api/users/me/location", body: [
                "city": city.city,
                "countryCode": city.countryCode,
                "countryName": city.countryName,
                "lat": city.latitude,
                "lng": city.longitude,
                "source": city.fromGPS ? "gps" : "manual",
                // Moving away from the club's city: the club is left in the same step (asked first)
                "leaveClub": leaveClub,
            ])
            Haptics.success()
            await SeasonStore.shared.load(force: true)
            if leaveClub { await ClubModel.shared.load(force: true) }
            phase = .idle
            return true
        } catch {
            phase = .failed(error.localizedDescription)
            return false
        }
    }
}

struct DetectedCity: Hashable {
    let city: String
    let countryCode: String
    let countryName: String
    let latitude: Double
    let longitude: Double
    /// Where you are now (any time); else chosen by hand (once every 30 days)
    var fromGPS = true
}

/// One location fix (approximate is enough: it only tells the city), asking for permission if needed.
@MainActor
final class OneShotLocation: NSObject, CLLocationManagerDelegate {
    struct Failure: Error {
        let message: String
    }

    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<CLLocation, Error>?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func current() async throws -> CLLocation {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CLLocation, Error>) in
            self.continuation = continuation
            switch manager.authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .denied, .restricted:
                finish(.failure(Failure(message: "KM2 no tiene permiso para usar tu ubicación. Actívalo en Ajustes.")))
            default:
                manager.requestLocation()
            }
        }
    }

    private func finish(_ result: Result<CLLocation, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    private func authorizationChanged() {
        guard continuation != nil else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            finish(.failure(Failure(message: "KM2 no tiene permiso para usar tu ubicación. Actívalo en Ajustes.")))
        default:
            break
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated {
            self.finish(.success(location))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            self.finish(.failure(error))
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            self.authorizationChanged()
        }
    }
}
