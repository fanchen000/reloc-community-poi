import CoreLocation
import Foundation
import MapKit
import SwiftUI

// Photon (Apache-2.0) uses OpenStreetMap data, which is in WGS-84.
// Public service: https://github.com/komoot/photon — light interactive use only.
// No account, API key, device location or background polling is needed.
private actor CommunityPOISearch {
    static let shared = CommunityPOISearch()

    struct Place: Sendable {
        let name: String
        let address: String
        let latitude: Double
        let longitude: Double
    }

    private struct Response: Decodable {
        struct Feature: Decodable {
            struct Geometry: Decodable {
                let type: String
                let coordinates: [Double]
            }
            struct Properties: Decodable {
                let name: String?
                let street: String?
                let housenumber: String?
                let district: String?
                let city: String?
                let county: String?
                let state: String?
                let country: String?
                let countrycode: String?
            }
            let geometry: Geometry
            let properties: Properties
        }
        let features: [Feature]
    }

    private struct Cached {
        let date: Date
        let places: [Place]
    }
    private var cache: [String: Cached] = [:]
    private var lastRequest = Date.distantPast
    private var cooldownUntil = Date.distantPast
    private var busy = false

    func search(_ query: String, chinaFirst: Bool) async throws -> [Place] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 160 else { return [] }
        let key = (chinaFirst ? "CN:" : "WORLD:") + text.lowercased()
        let now = Date()
        if let cached = cache[key], now.timeIntervalSince(cached.date) < 3600 {
            return cached.places
        }
        guard !busy, now >= cooldownUntil else { return [] }
        busy = true
        defer { busy = false }
        // A single explicit search, at most one request per second, with
        // a bounded cache. Do not send keystrokes or the current GPS position.
        let delay = 1.0 - now.timeIntervalSince(lastRequest)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "https"
        components.host = "photon.komoot.io"
        components.path = "/api/"
        components.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "limit", value: "12")]
        if chinaFirst { components.queryItems?.append(URLQueryItem(name: "countrycode", value: "CN")) }
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Reloc-Community-POI/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        lastRequest = Date()
        let (data, rawResponse) = try await URLSession.shared.data(for: request)
        guard let response = rawResponse as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if response.statusCode == 429 || response.statusCode == 503 {
            cooldownUntil = Date().addingTimeInterval(300)
        }
        guard response.statusCode == 200, data.count <= 1_000_000 else { throw URLError(.badServerResponse) }
        let result = try JSONDecoder().decode(Response.self, from: data)
        var places: [Place] = []
        for item in result.features.prefix(12) {
            let p = item.properties
            let coords = item.geometry.coordinates
            guard item.geometry.type == "Point", coords.count == 2,
                  coords[0].isFinite, coords[1].isFinite,
                  (-180.0...180.0).contains(coords[0]), (-90.0...90.0).contains(coords[1]),
                  !chinaFirst || p.countrycode?.uppercased() == "CN" else { continue }
            let name = p.name ?? p.street ?? p.city ?? ""
            guard !name.isEmpty else { continue }
            var address: [String] = []
            for part in [p.country, p.state, p.county, p.city, p.district, p.street, p.housenumber].compactMap({ $0 }) {
                if !part.isEmpty, !address.contains(part) { address.append(part) }
            }
            guard !places.contains(where: { $0.name == name && abs($0.latitude - coords[1]) < 0.00001 && abs($0.longitude - coords[0]) < 0.00001 }) else { continue }
            places.append(Place(name: name, address: address.joined(separator: " · "), latitude: coords[1], longitude: coords[0]))
        }
        // Prefer exact matches, then names containing all the query characters
        // in order (e.g. 状元桥小学 → 状元桥路小学). Keep the server's
        // relevance order within each group. Never auto-select a fuzzy result.
        func rank(_ name: String) -> Int {
            let needle = Array(text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN")))
            let haystack = Array(name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN")))
            if needle == haystack { return 0 }
            if String(haystack).contains(String(needle)) { return 1 }
            var index = 0
            for character in haystack where index < needle.count {
                if character == needle[index] { index += 1 }
            }
            return index == needle.count ? 2 : 3
        }
        places = places.enumerated().sorted { lhs, rhs in
            let a = rank(lhs.element.name), b = rank(rhs.element.name)
            return a == b ? lhs.offset < rhs.offset : a < b
        }.map(\.element)
        if cache.count >= 64, let oldest = cache.min(by: { $0.value.date < $1.value.date })?.key { cache.removeValue(forKey: oldest) }
        cache[key] = Cached(date: Date(), places: places)
        return places
    }
}

struct MapPickerView: View {
    @ObservedObject var viewModel: RelocViewModel
    @ObservedObject private var coreLocation: LiveCoreLocationMonitor
    @Environment(\.colorScheme) private var colorScheme
    let switchToConfig: () -> Void

    @State private var searchText = ""
    private struct SearchHit: Identifiable {
        let id = UUID()
        let name: String
        let address: String?
        let coordinate: CLLocationCoordinate2D
        let savedWGS: TargetLocation?
    }
    @State private var searchResults: [SearchHit] = []
    @State private var searchMessage: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var searchGeneration = UUID()
    @State private var isSearching = false
    @State private var cameraTarget: CLLocationCoordinate2D?
    @State private var showManualCoordinate = false
    @State private var showPlacesSheet = false
    @State private var showStopConfirm = false
    @State private var copiedAddressToast = false

    init(viewModel: RelocViewModel, switchToConfig: @escaping () -> Void) {
        self.viewModel = viewModel
        self._coreLocation = ObservedObject(wrappedValue: viewModel.coreLocation)
        self.switchToConfig = switchToConfig
    }

    var body: some View {
        ZStack(alignment: .top) {
            if viewModel.mapSource.isPureWGS84 {
                WebMercatorMapView(
                    activeCoordinate: viewModel.activeMapCoordinate,
                    isSessionRunning: viewModel.snapshot.isRunning,
                    pendingCoordinate: viewModel.pendingMapCoordinate,
                    mapSource: viewModel.mapSource,
                    cameraTarget: $cameraTarget,
                    onTapCoordinate: { coord in
                        RelocTheme.hapticLight()
                        viewModel.selectLocationFromMap(coord)
                    }
                )
                .ignoresSafeArea()
            } else {
                InteractiveMKMapView(
                    activeCoordinate: viewModel.activeMapCoordinate,
                    isSessionRunning: viewModel.snapshot.isRunning,
                    pendingCoordinate: viewModel.pendingMapCoordinate,
                    mapSource: viewModel.mapSource,
                    mapStyle: viewModel.mapStyle,
                    isDarkMode: colorScheme == .dark,
                    cameraTarget: $cameraTarget,
                    onTapCoordinate: { coord in
                        RelocTheme.hapticLight()
                        viewModel.selectLocationFromMap(coord)
                    }
                )
                .ignoresSafeArea()
            }

            VStack(spacing: 10) {
                searchBar
                if !searchResults.isEmpty {
                    searchResultsList
                }
                if let searchMessage {
                    Text(searchMessage)
                        .font(.caption)
                        .padding(8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                topStatusRow

                if let interrupted = viewModel.interruptedSession, !viewModel.snapshot.isRunning {
                    interruptedRecoveryBanner(interrupted)
                }

                Spacer()

                HStack {
                    Spacer()
                    rightControlDock
                }

                fixedLocationCard
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .padding(.top, 8)
        }
        .toolbarBackground(.hidden, for: .tabBar)
        .sheet(isPresented: $showManualCoordinate) {
            ManualCoordinateSheet(viewModel: viewModel) { coord in
                cameraTarget = coord
            }
        }
        .sheet(isPresented: $showPlacesSheet) {
            PlacesSheet(viewModel: viewModel) { coord in
                cameraTarget = coord
            }
        }
        .confirmationDialog("停止定位并恢复真实位置？", isPresented: $showStopConfirm, titleVisibility: .visible) {
            Button("停止并恢复", role: .destructive) {
                RelocTheme.hapticMedium()
                viewModel.stopAndRestore()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("停止后系统将逐步切回本机真实 GPS 位置。")
        }
    }

    // MARK: - Top Search Bar & Status Row

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(RelocTheme.accent)

            TextField("搜索地点或输入 纬度, 经度", text: $searchText)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { performSearch() }
                .onChange(of: searchText) { _ in
                    cancelSearch()
                    searchResults = []
                    searchMessage = nil
                }

            if isSearching {
                ProgressView().controlSize(.small)
            } else if !searchText.isEmpty {
                Button {
                    searchText = ""
                    searchResults = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            } else {
                Button {
                    RelocTheme.hapticLight()
                    showManualCoordinate = true
                } label: {
                    Image(systemName: "number.circle.fill")
                        .font(.system(size: 19))
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("手动输入坐标")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.7)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private var topStatusRow: some View {
        HStack(spacing: 8) {
            Button(action: switchToConfig) {
                HStack(spacing: 7) {
                    PulsingStatusDot(
                        color: statusDotColor,
                        isPulsing: viewModel.snapshot.isRunning
                    )
                    Text(statusPillTitle)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7)
                )
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
            }

            Spacer()

            if viewModel.snapshot.isRunning {
                HStack(spacing: 5) {
                    Image(systemName: "location.fill")
                        .font(.caption2)
                        .foregroundStyle(RelocTheme.emerald)
                    Text(String(format: "%.4f, %.4f", viewModel.targetLocation.latitude, viewModel.targetLocation.longitude))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
            }
        }
    }

    private var rightControlDock: some View {
        VStack(spacing: 10) {
            MapHUDIconButton(systemName: "bookmark.fill") {
                showPlacesSheet = true
            }

            Menu {
                Section("地图数据源") {
                    ForEach(MapSource.allCases) { source in
                        Button {
                            viewModel.mapSource = source
                        } label: {
                            Label(source.shortTitle, systemImage: viewModel.mapSource == source ? "checkmark" : "globe")
                        }
                    }
                }
                if viewModel.mapSource == .appleNative {
                    Section("Apple 地图样式") {
                        ForEach(MapDisplayStyle.allCases) { style in
                            Button {
                                viewModel.mapStyle = style
                            } label: {
                                Label(style.title, systemImage: viewModel.mapStyle == style ? "checkmark" : "map")
                            }
                        }
                    }
                }
                Section("坐标") {
                    Button { showManualCoordinate = true } label: {
                        Label("手动输入经纬度", systemImage: "number")
                    }
                }
            } label: {
                Image(systemName: "map.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 42, height: 42)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            }

            MapHUDIconButton(systemName: viewModel.snapshot.isRunning ? "scope" : "location.fill") {
                if !viewModel.snapshot.isRunning, let real = viewModel.coreLocation.latest {
                    cameraTarget = viewModel.toMapCoordinate(CLLocationCoordinate2D(latitude: real.latitude, longitude: real.longitude))
                } else {
                    viewModel.coreLocation.requestOneShot()
                    cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
                }
            }
        }
    }

    private var statusDotColor: Color {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return RelocTheme.emerald
        case .injectingPendingLock, .waitingSubscription:
            return viewModel.needsLocationServiceRefresh ? RelocTheme.amber : RelocTheme.accent
        case .connecting:
            return RelocTheme.amber
        case .idle:
            if viewModel.connectionVerified { return RelocTheme.emerald }
            return viewModel.pairingStatus.isLoaded ? RelocTheme.accent : RelocTheme.crimson
        }
    }

    private var statusPillTitle: String {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            return "外设定位已生效 ✓"
        case .injectingPendingLock:
            return viewModel.needsLocationServiceRefresh
                ? "待刷新生效 · 已发送 \(viewModel.snapshot.packetsAcknowledged)"
                : "切换定位中 · 已发送 \(viewModel.snapshot.packetsAcknowledged)"
        case .waitingSubscription:
            return viewModel.subscriptionTimedOut
                ? "鉴权成功 · 系统未订阅 GPS"
                : "已鉴权 · 等待系统订阅…"
        case .connecting:
            return viewModel.snapshot.lastError == nil ? "建立回环连接中…" : "回环中断 · 正在重连"
        case .idle:
            if viewModel.connectionVerified { return "回环已就绪" }
            return viewModel.pairingStatus.isLoaded ? "已配对 · 可一键定位" : "未配对设备"
        }
    }

    private var searchResultsList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(searchResults.prefix(12))) { item in
                    Button {
                        RelocTheme.hapticLight()
                        cancelSearch()
                        if let saved = item.savedWGS {
                            viewModel.selectWGSLocation(saved, name: item.name, address: item.address)
                        } else {
                            viewModel.selectSearchResultCoordinate(item.coordinate, name: item.name, address: item.address)
                        }
                        cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
                        searchResults = []
                        searchText = ""
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "mappin.circle.fill")
                                .foregroundStyle(RelocTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if let title = item.address {
                                    Text(title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    Divider().padding(.leading, 40)
                }
            }
        }
        .frame(maxHeight: 230)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7))
        .shadow(color: .black.opacity(0.14), radius: 12, y: 6)
    }

    private func interruptedRecoveryBanner(_ record: InterruptedSessionRecord) -> some View {
        HStack(spacing: 10) {
            SettingsIconBadge(systemName: "arrow.counterclockwise", color: RelocTheme.amber)
            VStack(alignment: .leading, spacing: 1) {
                Text("上次定位会话意外中断")
                    .font(.caption.weight(.bold))
                Text("恢复上次位置：\(record.placeName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("恢复") {
                RelocTheme.hapticMedium()
                viewModel.resumeInterruptedSession()
                cameraTarget = viewModel.activeMapCoordinate
            }
            .font(.caption.weight(.bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(RelocTheme.amber, in: Capsule())
            .foregroundStyle(.white)

            Button {
                viewModel.dismissInterruptedSession()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(RelocTheme.amber.opacity(0.35), lineWidth: 0.8))
    }

    // MARK: - Bottom Fixed Location Card

    private var sheetGrabber: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.3))
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 2)
    }

    private var fixedLocationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sheetGrabber

            HStack(alignment: .center, spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill((viewModel.pendingLocation != nil ? RelocTheme.amber : (viewModel.snapshot.isRunning ? RelocTheme.emerald : RelocTheme.accent)).opacity(0.16))
                        .frame(width: 42, height: 42)
                    Image(systemName: viewModel.pendingLocation != nil ? "mappin.and.ellipse" : (viewModel.snapshot.isRunning ? "location.fill" : "mappin.circle.fill"))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(viewModel.pendingLocation != nil ? RelocTheme.amber : (viewModel.snapshot.isRunning ? RelocTheme.emerald : RelocTheme.accent))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.selectedPlaceName)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Text(viewModel.selectedPlaceAddress.isEmpty
                             ? String(format: "%.5f, %.5f", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude)
                             : viewModel.selectedPlaceAddress)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button {
                            let text = "\(viewModel.selectedPlaceName) (\(String(format: "%.6f, %.6f", viewModel.inspectedLocation.latitude, viewModel.inspectedLocation.longitude)))"
                            UIPasteboard.general.string = text
                            RelocTheme.hapticLight()
                            copiedAddressToast = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedAddressToast = false }
                        } label: {
                            Image(systemName: copiedAddressToast ? "checkmark.circle.fill" : "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(copiedAddressToast ? RelocTheme.emerald : RelocTheme.accent)
                        }
                    }
                }

                Spacer()

                Button {
                    RelocTheme.hapticLight()
                    viewModel.toggleFavoriteForInspected()
                } label: {
                    Image(systemName: viewModel.isCurrentInspectedFavorite ? "heart.fill" : "heart")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(viewModel.isCurrentInspectedFavorite ? .pink : .secondary)
                        .frame(width: 34, height: 34)
                        .background(Color.secondary.opacity(0.12), in: Circle())
                }

                if viewModel.pendingLocation != nil {
                    Button {
                        viewModel.clearPendingSelection()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .background(Color.secondary.opacity(0.12), in: Circle())
                    }
                }
            }

            if !viewModel.pairingStatus.isLoaded {
                Button(action: switchToConfig) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(RelocTheme.amber)
                        Text("尚未配对这台 iPhone，前往「设备连接」一键配对").font(.caption.weight(.semibold))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                    }
                    .padding(10)
                    .background(RelocTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .foregroundStyle(.primary)
            } else if coreLocation.authorizationStatus == .denied || coreLocation.authorizationStatus == .restricted {
                HStack(spacing: 8) {
                    Image(systemName: "location.slash.fill").foregroundStyle(RelocTheme.crimson)
                    Text("未开启定位权限，无法自动触发外设订阅").font(.caption.weight(.semibold))
                    Spacer()
                    Button("去开启") {
                        viewModel.openAppSettings()
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RelocTheme.crimson, in: Capsule())
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(RelocTheme.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.snapshot.isRunning {
                liveTriggerStatusBanner
            } else if viewModel.isVerifyingConnection {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在验证回环与实时配对端口，验证通过后自动开始定位…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .background(RelocTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            } else if viewModel.isRestoringRealLocation {
                restoreLocationStatusBanner
            } else if viewModel.realLocationRestoredNotice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(RelocTheme.emerald)
                    Text("已恢复本机真实 GPS 定位")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RelocTheme.emerald)
                    Spacer()
                }
                .padding(10)
                .background(RelocTheme.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if viewModel.connectionCheckFailed {
                VStack(alignment: .leading, spacing: 8) {
                    Label("设备回环不可用，尚未开始定位", systemImage: "wifi.exclamationmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RelocTheme.crimson)
                    Text(viewModel.deviceConnectionStatus)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    HStack {
                        Button("启动 LocalDevVPN") { viewModel.openLocalDevVPN() }
                        Button("设备连接检查") { switchToConfig() }
                    }
                    .font(.caption.weight(.semibold))
                }
                .padding(10)
                .background(RelocTheme.crimson.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            } else if let err = viewModel.snapshot.lastError {
                Text("上次错误：\(err)")
                    .font(.caption)
                    .foregroundStyle(RelocTheme.crimson)
                    .lineLimit(2)
            }

            HStack(spacing: 10) {
                if viewModel.snapshot.isRunning {
                    if viewModel.pendingLocation != nil {
                        RelocPrimaryButton(
                            title: "更新到此位置",
                            systemImage: "paperplane.fill",
                            gradient: RelocTheme.accentGradient
                        ) {
                            viewModel.applyPendingLocationUpdate()
                        }
                    }
                    RelocPrimaryButton(
                        title: "停止并恢复",
                        systemImage: "stop.fill",
                        gradient: RelocTheme.crimsonGradient
                    ) {
                        showStopConfirm = true
                    }
                } else {
                    RelocPrimaryButton(
                        title: "开始定位",
                        systemImage: "paperplane.fill",
                        gradient: RelocTheme.accentGradient,
                        disabled: !viewModel.canStartSession
                    ) {
                        viewModel.start(mode: .send)
                    }
                }
            }
        }
        .relocGlassCard(cornerRadius: 24, padding: 15)
    }

    @ViewBuilder
    private var restoreLocationStatusBanner: some View {
        if viewModel.needsRestoreLocationRefresh {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(RelocTheme.amber)
                    Text("外设连接已断开，但系统仍在缓存上次定位（室内弱信号常见）。点击下方一键刷新定位服务即可立即恢复真实位置。")
                        .font(.caption2)
                        .foregroundStyle(.primary)
                }
                Button {
                    RelocTheme.hapticMedium()
                    viewModel.launchOneTapRestoreRefresh()
                } label: {
                    Label("一键刷新定位服务（恢复真实位置）", systemImage: "pip.enter")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RelocTheme.amber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }
            }
            .padding(10)
            .background(RelocTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("已发送断开与失效报文，正在唤醒本机真实 GPS 恢复定位…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("立即刷新") {
                    RelocTheme.hapticLight()
                    viewModel.launchOneTapRestoreRefresh()
                }
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                .foregroundStyle(RelocTheme.accent)
            }
            .padding(9)
            .background(RelocTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    @ViewBuilder
    private var liveTriggerStatusBanner: some View {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(RelocTheme.emerald)
                VStack(alignment: .leading, spacing: 1) {
                    Text("系统已确认外设 GPS 来源")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(RelocTheme.emerald)
                    Text("系统已确认外设来源（isProducedByAccessory = true），可直接切去任意 App")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(10)
            .background(RelocTheme.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .injectingPendingLock where viewModel.needsLocationServiceRefresh:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "bolt.circle.fill").foregroundStyle(RelocTheme.amber)
                    Text("NMEA 已发送，但系统尚未报告外设定位。可按指引刷新定位服务，然后等待来源确认。")
                        .font(.caption2)
                        .foregroundStyle(.primary)
                }
                if let distance = liveFixDistanceMeters, distance > 500 {
                    Text(String(format: "实测位置距离目标 %.1f 公里；系统尚未采用目标 GPS。已发送 %d 包只说明传输成功。",
                                distance / 1_000, viewModel.snapshot.packetsAcknowledged))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(RelocTheme.crimson)
                }
                HStack(spacing: 8) {
                    Button {
                        RelocTheme.hapticMedium()
                        viewModel.launchOneTapLocationRefresh()
                    } label: {
                        Label("一键刷新定位服务（浮窗指引）", systemImage: "pip.enter")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RelocTheme.amber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    Button {
                        RelocTheme.hapticLight()
                        viewModel.retryAutoLock()
                    } label: {
                        Text("重试")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.primary)
                    }
                }
            }
            .padding(10)
            .background(RelocTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .waitingSubscription where viewModel.subscriptionTimedOut:
            VStack(alignment: .leading, spacing: 8) {
                Label("系统未请求外设 GPS 订阅（0xFFFA）", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(RelocTheme.amber)
                Text("MFi 鉴权通过，但自动唤醒后仍未收到系统订阅，尚未发送目标 GPS 坐标。")
                    .font(.caption2)
                Text("已验证的恢复方法：设置 → 隐私与安全性 → 定位服务，关闭约 7 秒再重新打开。若设置入口停在「App」，请返回设置首页进入「隐私与安全性」。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button {
                        viewModel.launchOneTapLocationRefresh()
                    } label: {
                        Label("打开设置并刷新", systemImage: "location.circle")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RelocTheme.amber, in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(.white)
                    }
                    Button("重试订阅") {
                        viewModel.retryAutoLock()
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(10)
            .background(RelocTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

        case .connecting where viewModel.snapshot.lastError != nil:
            VStack(alignment: .leading, spacing: 6) {
                Label("设备回环连接中断，正在重连", systemImage: "wifi.exclamationmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(RelocTheme.crimson)
                Text(viewModel.snapshot.lastError ?? "请检查 10.7.0.1 的本地回环 VPN。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                Button("检查设备连接") {
                    switchToConfig()
                }
                .font(.caption.weight(.medium))
                Button("启用 LocalDevVPN") {
                    viewModel.openLocalDevVPN()
                }
                .font(.caption.weight(.semibold))
            }
            .padding(10)
            .background(RelocTheme.crimson.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))

        default:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(
                    viewModel.injectionPhase == .connecting
                        ? "正在连接设备回环并完成 MFi 鉴权…"
                        : (viewModel.injectionPhase == .waitingSubscription
                            ? "鉴权成功，正在自动唤醒系统外设 GPS 订阅…"
                            : "正在高速注入 NMEA 坐标，等待系统锁定外设源…")
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                Spacer()
                if viewModel.snapshot.authenticated {
                    Button("定位服务刷新") {
                        RelocTheme.hapticLight()
                        viewModel.launchOneTapLocationRefresh()
                    }
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RelocTheme.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(RelocTheme.accent)
                }
            }
            .padding(9)
            .background(RelocTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    private var liveFixDistanceMeters: CLLocationDistance? {
        guard coreLocation.isMonitoring, let sample = coreLocation.latest,
              (-2.0...10.0).contains(Date().timeIntervalSince(sample.timestamp))
        else { return nil }
        let target = CLLocation(latitude: viewModel.targetLocation.latitude,
                                longitude: viewModel.targetLocation.longitude)
        let reported = CLLocation(latitude: sample.latitude, longitude: sample.longitude)
        return target.distance(from: reported)
    }

    // MARK: - Search Action

    private func cancelSearch() {
        searchGeneration = UUID()
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    private func localMatches(_ query: String) -> [SearchHit] {
        let needle = query.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
        var hits: [SearchHit] = []
        func append(_ name: String, _ subtitle: String?, _ lat: Double, _ lon: Double, _ alt: Double, _ source: String) {
            let haystack = (name + " " + (subtitle ?? "")).folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
            guard haystack.contains(needle) else { return }
            let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            guard CLLocationCoordinate2DIsValid(coord), !hits.contains(where: {
                $0.name == name && abs($0.coordinate.latitude - lat) < 0.00001 && abs($0.coordinate.longitude - lon) < 0.00001
            }) else { return }
            hits.append(SearchHit(name: name, address: source + " · " + (subtitle ?? name), coordinate: coord, savedWGS: TargetLocation(latitude: lat, longitude: lon, altitude: alt)))
        }
        for place in viewModel.favorites {
            append(place.name, place.subtitle, place.latitude, place.longitude, place.altitude, "收藏")
        }
        for place in viewModel.recents {
            append(place.name, place.subtitle, place.latitude, place.longitude, place.altitude, "历史")
        }
        return Array(hits.prefix(12))
    }

    @MainActor
    private func performSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cancelSearch()
        searchMessage = nil
        searchResults = []

        let parts = trimmed.replacingOccurrences(of: "，", with: ",").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
           (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) {
            viewModel.selectWGSLocation(TargetLocation(latitude: lat, longitude: lon, altitude: viewModel.targetLocation.altitude))
            cameraTarget = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
            searchResults = []
            searchText = ""
            return
        }

        let local = localMatches(trimmed)
        searchResults = local
        if local.contains(where: { $0.name == trimmed }) { return }
        isSearching = true
        let generation = searchGeneration
        let center = viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate
        searchTask = Task { @MainActor in
            let containsHan = trimmed.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
            let chinaFirst = containsHan || !CoordinateTransform.isOutsideChina(lat: center.latitude, lon: center.longitude)
            // Community search is independent of the selected basemap. Its
            // GeoJSON is already WGS-84, so never use the Apple GCJ-02 path.
            var places = (try? await CommunityPOISearch.shared.search(trimmed, chinaFirst: chinaFirst)) ?? []
            guard !Task.isCancelled, searchGeneration == generation else { return }
            if places.isEmpty && chinaFirst {
                places = (try? await CommunityPOISearch.shared.search(trimmed, chinaFirst: false)) ?? []
            }
            guard !Task.isCancelled, searchGeneration == generation else { return }
            let community = places.map { place in
                SearchHit(name: place.name,
                          address: "OpenStreetMap · " + place.address,
                          coordinate: CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude),
                          savedWGS: TargetLocation(latitude: place.latitude, longitude: place.longitude, altitude: viewModel.inspectedLocation.altitude))
            }
            searchResults = Array((local + community).prefix(12))
            let region = MKCoordinateRegion(center: center, latitudinalMeters: 80_000, longitudinalMeters: 80_000)
            var items: [MKMapItem] = []
            for regional in [true, false] {
                guard !Task.isCancelled, searchGeneration == generation else { return }
                let request = MKLocalSearch.Request()
                request.naturalLanguageQuery = trimmed
                request.resultTypes = [.address, .pointOfInterest]
                if regional && CLLocationCoordinate2DIsValid(center) { request.region = region }
                do {
                    let response = try await MKLocalSearch(request: request).start()
                    items = response.mapItems
                    if !items.isEmpty { break }
                } catch {
                    if Task.isCancelled { return }
                }
            }
            guard !Task.isCancelled, searchGeneration == generation else { return }
            let remote = items.compactMap { item -> SearchHit? in
                let coord = item.placemark.coordinate
                guard CLLocationCoordinate2DIsValid(coord) else { return nil }
                return SearchHit(name: item.name ?? "未知地点", address: item.placemark.title, coordinate: coord, savedWGS: nil)
            }
            let merged = local + (chinaFirst ? community + remote : remote + community)
            var unique: [SearchHit] = []
            for hit in merged {
                let canonical = hit.savedWGS.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                    ?? (viewModel.gcj02CorrectionEnabled && !CoordinateTransform.isOutsideChina(lat: hit.coordinate.latitude, lon: hit.coordinate.longitude)
                        ? CoordinateTransform.gcj02ToWGS84(lat: hit.coordinate.latitude, lon: hit.coordinate.longitude) : hit.coordinate)
                if !unique.contains(where: { existing in
                    guard existing.name == hit.name else { return false }
                    let previous = existing.savedWGS.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                        ?? (viewModel.gcj02CorrectionEnabled && !CoordinateTransform.isOutsideChina(lat: existing.coordinate.latitude, lon: existing.coordinate.longitude)
                            ? CoordinateTransform.gcj02ToWGS84(lat: existing.coordinate.latitude, lon: existing.coordinate.longitude) : existing.coordinate)
                    return abs(previous.latitude - canonical.latitude) < 0.0003 && abs(previous.longitude - canonical.longitude) < 0.0003
                }) { unique.append(hit) }
            }
            searchResults = Array(unique.prefix(12))
            isSearching = false
            searchTask = nil
            if searchResults.isEmpty {
                searchMessage = "没有找到地点。试试输入城市＋区县＋地点全名，或直接输入经纬度。"
            }
        }
    }
}

// MARK: - Interactive MKMapView Wrapper

private struct InteractiveMKMapView: UIViewRepresentable {
    let activeCoordinate: CLLocationCoordinate2D
    let isSessionRunning: Bool
    let pendingCoordinate: CLLocationCoordinate2D?
    let mapSource: MapSource
    let mapStyle: MapDisplayStyle
    let isDarkMode: Bool
    @Binding var cameraTarget: CLLocationCoordinate2D?
    let onTapCoordinate: (CLLocationCoordinate2D) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapCoordinate: onTapCoordinate)
    }

    func makeUIView(context: Context) -> RelocMKMapView {
        let mapView = RelocMKMapView(frame: .zero)
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        mapView.showsScale = true

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        mapView.addGestureRecognizer(tap)

        applyMapSource(to: mapView, context: context)

        let activeAnn = TaggedAnnotation(kind: .active)
        activeAnn.coordinate = activeCoordinate
        activeAnn.title = "当前位置"
        mapView.addAnnotation(activeAnn)
        context.coordinator.activeAnnotation = activeAnn

        let region = MKCoordinateRegion(
            center: activeCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        )
        mapView.setRegion(region, animated: false)
        return mapView
    }

    func updateUIView(_ uiView: RelocMKMapView, context: Context) {
        context.coordinator.onTapCoordinate = onTapCoordinate
        context.coordinator.isSessionRunning = isSessionRunning

        applyMapSource(to: uiView, context: context)

        if let activeAnn = context.coordinator.activeAnnotation {
            if abs(activeAnn.coordinate.latitude - activeCoordinate.latitude) > 1e-9 ||
               abs(activeAnn.coordinate.longitude - activeCoordinate.longitude) > 1e-9 {
                activeAnn.coordinate = activeCoordinate
            }
            if let markerView = uiView.view(for: activeAnn) as? MKMarkerAnnotationView {
                markerView.markerTintColor = isSessionRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
            }
        }

        if let pending = pendingCoordinate {
            if let existing = context.coordinator.pendingAnnotation {
                existing.coordinate = pending
            } else {
                let ann = TaggedAnnotation(kind: .pending)
                ann.coordinate = pending
                ann.title = "待更新位置"
                uiView.addAnnotation(ann)
                context.coordinator.pendingAnnotation = ann
            }
        } else if let existing = context.coordinator.pendingAnnotation {
            uiView.removeAnnotation(existing)
            context.coordinator.pendingAnnotation = nil
        }

        if let target = cameraTarget {
            let region = MKCoordinateRegion(
                center: target,
                span: uiView.region.span.latitudeDelta > 0.25
                    ? MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
                    : uiView.region.span
            )
            uiView.setRegion(region, animated: true)
            DispatchQueue.main.async {
                cameraTarget = nil
            }
        }
    }

    private func applyMapSource(to mapView: RelocMKMapView, context: Context) {
        mapView.hideNativeAttribution = mapSource.isPureWGS84

        if mapSource == .appleNative {
            if let overlay = context.coordinator.tileOverlay {
                mapView.removeOverlay(overlay)
                context.coordinator.tileOverlay = nil
                context.coordinator.appliedTileKey = nil
            }
            switch mapStyle {
            case .standard: mapView.mapType = .standard
            case .satellite: mapView.mapType = .satellite
            case .hybrid: mapView.mapType = .hybrid
            }
            return
        }

        let key = mapSource.rawValue
        guard context.coordinator.appliedTileKey != key else { return }

        if let existing = context.coordinator.tileOverlay {
            mapView.removeOverlay(existing)
        }
        mapView.mapType = .standard
        let overlay = GlobalWGSTileOverlay(source: mapSource, isDarkMode: isDarkMode)
        mapView.addOverlay(overlay, level: .aboveLabels)
        context.coordinator.tileOverlay = overlay
        context.coordinator.appliedTileKey = key
    }

    final class TaggedAnnotation: MKPointAnnotation {
        enum Kind { case active, pending }
        let kind: Kind
        init(kind: Kind) {
            self.kind = kind
            super.init()
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onTapCoordinate: (CLLocationCoordinate2D) -> Void
        var isSessionRunning = false
        var activeAnnotation: TaggedAnnotation?
        var pendingAnnotation: TaggedAnnotation?
        var tileOverlay: MKTileOverlay?
        var appliedTileKey: String?

        init(onTapCoordinate: @escaping (CLLocationCoordinate2D) -> Void) {
            self.onTapCoordinate = onTapCoordinate
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            onTapCoordinate(coord)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let tile = overlay as? MKTileOverlay {
                return MKTileOverlayRenderer(tileOverlay: tile)
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let tagged = annotation as? TaggedAnnotation else { return nil }
            let id = tagged.kind == .active ? "reloc.active" : "reloc.pending"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.displayPriority = .required
            if tagged.kind == .active {
                view.markerTintColor = isSessionRunning ? UIColor(RelocTheme.emerald) : UIColor(RelocTheme.accent)
                view.glyphImage = UIImage(systemName: "location.fill")
            } else {
                view.markerTintColor = UIColor(RelocTheme.amber)
                view.glyphImage = UIImage(systemName: "mappin")
            }
            return view
        }
    }
}

/// MKMapView subclass that suppresses the underlying MapKit/AutoNavi attribution logo
/// when custom WGS-84 tiles completely replace map content (`canReplaceMapContent = true`).
private final class RelocMKMapView: MKMapView {
    var hideNativeAttribution: Bool = false {
        didSet {
            updateAttributionSubviews()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateAttributionSubviews()
    }

    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        updateAttributionSubviews()
    }

    private func updateAttributionSubviews() {
        Self.applyAttributionVisibility(in: self, hide: hideNativeAttribution, depth: 0)
    }

    private static func applyAttributionVisibility(in root: UIView, hide: Bool, depth: Int) {
        guard depth <= 4 else { return }
        for subview in root.subviews {
            let className = String(describing: type(of: subview))
            // Never touch map rendering canvas, overlays, annotations, compass, or scale bar.
            if className.contains("BasicMap")
                || className.contains("VKMap")
                || className.contains("Annotation")
                || className.contains("Overlay")
                || className.contains("Compass")
                || className.contains("Scale") {
                continue
            }
            if isAttributionView(subview, className: className) {
                subview.isHidden = hide
                subview.alpha = hide ? 0.0 : 1.0
                continue
            }
            applyAttributionVisibility(in: subview, hide: hide, depth: depth + 1)
        }
    }

    private static func isAttributionView(_ view: UIView, className: String) -> Bool {
        if className.localizedCaseInsensitiveContains("Attribution")
            || className.localizedCaseInsensitiveContains("Logo")
            || className.localizedCaseInsensitiveContains("Legal") {
            return true
        }
        if let label = view as? UILabel, let text = label.text,
           (text.contains("高德") || text.localizedCaseInsensitiveContains("AutoNavi") || text.contains("法律") || text.localizedCaseInsensitiveContains("Legal")) {
            return true
        }
        return false
    }
}

/// High-DPI cached global WGS-84 tile overlay (`canReplaceMapContent = true`) that completely replaces
/// AutoNavi/AMap tiles on Mainland China devices while keeping MapKit gestures, annotations, and search.
private final class GlobalWGSTileOverlay: MKTileOverlay {
    private let source: MapSource
    private let isDarkMode: Bool

    private static let tileSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 128 * 1024 * 1024,
            diskPath: "reloc_map_tiles"
        )
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpAdditionalHeaders = [
            "User-Agent": "Reloc/1.0 (iOS; https://github.com/reloc)",
        ]
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config)
    }()

    init(source: MapSource, isDarkMode: Bool) {
        self.source = source
        self.isDarkMode = isDarkMode
        super.init(urlTemplate: nil)
        self.canReplaceMapContent = true
        self.minimumZ = 0
        self.maximumZ = 19
        self.tileSize = CGSize(width: 256, height: 256)
    }

    override func url(forTilePath path: MKTileOverlayPath) -> URL {
        switch source {
        case .globalStreet:
            return URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/\(path.z)/\(path.y)/\(path.x)")!
        case .globalOSM:
            return URL(string: "https://tile.openstreetmap.org/\(path.z)/\(path.x)/\(path.y).png")!
        case .globalSatellite:
            return URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/\(path.z)/\(path.y)/\(path.x)")!
        case .appleNative:
            return URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/\(path.z)/\(path.y)/\(path.x)")!
        }
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        let tileURL = url(forTilePath: path)
        var req = URLRequest(url: tileURL)
        req.cachePolicy = .returnCacheDataElseLoad
        Self.tileSession.dataTask(with: req) { data, response, error in
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                result(nil, NSError(domain: "RelocTileOverlay", code: http.statusCode))
                return
            }
            result(data, error)
        }.resume()
    }
}

// MARK: - Places Sheet (Favorites + Recent 30 History + Rename)

private struct PlacesSheet: View {
    @ObservedObject var viewModel: RelocViewModel
    let onSelect: (CLLocationCoordinate2D) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var tab = 0
    @State private var newFavoriteName = ""
    @State private var renamingFavorite: FavoriteLocation?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("分类", selection: $tab) {
                    Text("收藏 (\(viewModel.favorites.count))").tag(0)
                    Text("最近记录 (\(viewModel.recents.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                List {
                    if tab == 0 {
                        Section("收藏当前选中位置") {
                            HStack {
                                TextField("输入名称", text: $newFavoriteName)
                                Button("保存") {
                                    viewModel.saveCurrentAsFavorite(name: newFavoriteName)
                                    newFavoriteName = ""
                                }
                                .disabled(newFavoriteName.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                        }

                        Section("已保存收藏") {
                            if viewModel.favorites.isEmpty {
                                Text("暂无收藏地点").foregroundStyle(.secondary)
                            } else {
                                ForEach(viewModel.favorites) { fav in
                                    Button {
                                        viewModel.selectWGSLocation(
                                            TargetLocation(latitude: fav.latitude, longitude: fav.longitude, altitude: fav.altitude),
                                            name: fav.name,
                                            address: fav.subtitle
                                        )
                                        onSelect(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
                                        dismiss()
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(fav.name).foregroundStyle(.primary)
                                            Text(fav.subtitle ?? String(format: "%.5f, %.5f", fav.latitude, fav.longitude))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            viewModel.deleteFavorite(id: fav.id)
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                        Button {
                                            renameText = fav.name
                                            renamingFavorite = fav
                                        } label: {
                                            Label("重命名", systemImage: "pencil")
                                        }
                                        .tint(.orange)
                                    }
                                }
                            }
                        }
                    } else {
                        Section {
                            if viewModel.recents.isEmpty {
                                Text("暂无最近使用记录").foregroundStyle(.secondary)
                            } else {
                                ForEach(viewModel.recents) { item in
                                    Button {
                                        viewModel.selectWGSLocation(
                                            TargetLocation(latitude: item.latitude, longitude: item.longitude, altitude: item.altitude),
                                            name: item.name,
                                            address: item.subtitle
                                        )
                                        onSelect(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
                                        dismiss()
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.name).foregroundStyle(.primary)
                                            Text(item.subtitle ?? String(format: "%.5f, %.5f", item.latitude, item.longitude))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            viewModel.deleteRecent(id: item.id)
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        } header: {
                            HStack {
                                Text("最近使用（最多 30 条）")
                                Spacer()
                                if !viewModel.recents.isEmpty {
                                    Button("清空") { viewModel.clearRecents() }
                                        .font(.caption)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("收藏与历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("重命名收藏", isPresented: Binding(
                get: { renamingFavorite != nil },
                set: { if !$0 { renamingFavorite = nil } }
            )) {
                TextField("新名称", text: $renameText)
                Button("取消", role: .cancel) { renamingFavorite = nil }
                Button("保存") {
                    if let fav = renamingFavorite {
                        viewModel.renameFavorite(id: fav.id, newName: renameText)
                    }
                    renamingFavorite = nil
                }
            }
        }
    }
}

private struct ManualCoordinateSheet: View {
    @ObservedObject var viewModel: RelocViewModel
    let onApply: (CLLocationCoordinate2D) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var latText = ""
    @State private var lonText = ""
    @State private var altText = ""
    @State private var favoriteName = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("WGS-84 坐标") {
                    TextField("纬度 (-90 ~ 90)", text: $latText)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("经度 (-180 ~ 180)", text: $lonText)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("海拔 (米)", text: $altText)
                        .keyboardType(.numbersAndPunctuation)
                }

                Section("保存到收藏（可选）") {
                    TextField("地点名称", text: $favoriteName)
                }
            }
            .navigationTitle("手动输入坐标")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        if let lat = Double(latText), let lon = Double(lonText),
                           (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) {
                            let alt = Double(altText) ?? viewModel.inspectedLocation.altitude
                            viewModel.selectWGSLocation(
                                TargetLocation(latitude: lat, longitude: lon, altitude: alt),
                                name: favoriteName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : favoriteName
                            )
                            if !favoriteName.trimmingCharacters(in: .whitespaces).isEmpty {
                                viewModel.saveCurrentAsFavorite(name: favoriteName)
                            }
                            onApply(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                let loc = viewModel.inspectedLocation
                latText = String(format: "%.6f", loc.latitude)
                lonText = String(format: "%.6f", loc.longitude)
                altText = String(format: "%.1f", loc.altitude)
            }
        }
    }
}
