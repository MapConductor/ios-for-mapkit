import CoreLocation
import MapKit
@_spi(MapConductorDriver) import MapConductorCore

@MainActor
final class MapKitMarkerController: AbstractMarkerController<MKPointAnnotation, MapKitMarkerRenderer> {
    private weak var mapView: MKMapView?

    private let onUpdateInfoBubble: (String) -> Void

    init(mapView: MKMapView?, onUpdateInfoBubble: @escaping (String) -> Void) {
        self.mapView = mapView
        self.onUpdateInfoBubble = onUpdateInfoBubble

        let markerManager = MarkerManager<MKPointAnnotation>.defaultManager()
        let renderer = MapKitMarkerRenderer(mapView: mapView, markerManager: markerManager)
        super.init(markerManager: markerManager, renderer: renderer)
    }

    /// The tile server may have been restarted on another port: called on
    /// every content, as the list itself (from the scope's marker collector,
    /// ``MapViewBinder``) only comes when it changes.
    func refreshTilesIfServerMoved() {
        refreshTileLayerIfNeeded()
    }

    func getMarkerState(for id: String) -> MarkerState? {
        markerManager.getEntity(id)?.state
    }

    /// 最後に `add(data:)` で受け取った一覧の state。登録が終わる前
    /// （MapKit は `addAnnotation` の直後にビューを求めることがある）にも引ける。
    func syncedMarkerState(for id: String) -> MarkerState? {
        markerStatesById[id]
    }

    private var markerStatesById: [String: MarkerState] = [:]

    func getIcon(for state: MarkerState) -> BitmapIcon {
        let resolvedIcon = state.icon ?? DefaultMarkerIcon()
        return resolvedIcon.toBitmapIcon()
    }

    // MARK: - Marker tiling

    var tilingOptions: MarkerTilingOptions = .Default
    private var tileRenderer: MarkerTileRenderer<MKPointAnnotation>?
    private var tileRouteId: String?
    private var tiledMarkerIds: Set<String> = []
    /// タイル URL の版。マーカーが変わるたびに上げ、地図に描画済みのタイルを取り直させる。
    private var tileVersion: Int64 = 0
    private var tileRefreshScheduled = false
    private var tileOverlay: MKTileOverlay?
    private var lastServerBaseUrl: String = ""
    private let defaultMarkerIconForTiling: BitmapIcon = DefaultMarkerIcon().toBitmapIcon()

    private static var retinaAwareTileSize: Int {
        256 * max(1, Int(UIScreen.main.scale))
    }

    private func setupTileRenderer() {
        let routeId = "mapconductor-markers-\(UUID().uuidString)"
        let contentScale = Double(UIScreen.main.scale)
        let baseCallback = tilingOptions.iconScaleCallback
        let scaledCallback: ((MarkerState, Int) -> Double)? = { state, zoom in
            (baseCallback?(state, zoom) ?? 1.0) * contentScale
        }
        MCLog.marker("MapKitMarkerController.setupTileRenderer tileSize=\(Self.retinaAwareTileSize) contentScale=\(contentScale) routeId=\(routeId)")
        let renderer = MarkerTileRenderer<MKPointAnnotation>(
            markerManager: markerManager,
            tileSize: Self.retinaAwareTileSize,
            cacheSizeBytes: tilingOptions.cacheSize,
            debugTileOverlay: tilingOptions.debugTileOverlay,
            iconScaleCallback: scaledCallback,
            // MapLibre と同じく tilingOptions から。渡し忘れると 14px の間引きが
            // 黙って無効になり、密なデータで描画も突き合わせも重くなる（実際に
            // ここが 0 のままだった）。
            declutterPx: tilingOptions.declutterPx
        )
        TileServerRegistry.get().register(routeId: routeId, provider: renderer)
        tileRenderer = renderer
        tileRouteId = routeId
    }

    /// タイル担当のマーカーが変わったら、タイルを描き直させる。
    ///
    /// タイル担当のマーカーはネイティブのマーカーを持たないので、基底の `update` は
    /// 管理表を書き換えるだけで地図には何も届かない。アイコンや位置をその場で
    /// 書き換えても、描画済みのタイルは古い絵のまま残っていた。
    override func update(state: MarkerState) async {
        await super.update(state: state)
        guard tiledMarkerIds.contains(state.id) else { return }
        scheduleTileRefresh()
    }

    /// 描き直しは 1 回にまとめる。ラベルの付け替えのように数百本が続けて変わると、
    /// 1 本ごとに層を作り直して、そのたびに地図が全タイルを取り直す。
    private func scheduleTileRefresh() {
        guard !tileRefreshScheduled else { return }
        tileRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.tileRefreshScheduled = false
            guard let tileRenderer = self.tileRenderer else { return }
            tileRenderer.invalidate()
            self.tileVersion += 1
            self.updateTileOverlay(hasTiledMarkers: !self.tiledMarkerIds.isEmpty)
        }
    }

    override func add(data: [MarkerState]) async {
        var byId: [String: MarkerState] = [:]
        byId.reserveCapacity(data.count)
        for state in data { byId[state.id] = state }
        markerStatesById = byId
        guard tilingOptions.enabled else {
            MCLog.marker("MapKitMarkerController.add tilingDisabled count=\(data.count)")
            await super.add(data: data)
            return
        }
        if tileRenderer == nil { setupTileRenderer() }

        let shouldTileAll = data.count >= tilingOptions.minMarkerCount
        MCLog.marker("MapKitMarkerController.add count=\(data.count) minMarkerCount=\(tilingOptions.minMarkerCount) shouldTileAll=\(shouldTileAll)")
        var localTiledMarkerIds = tiledMarkerIds
        let result = await MarkerIngestionEngine.ingest(
            data: data,
            markerManager: markerManager,
            renderer: renderer,
            defaultMarkerIcon: defaultMarkerIconForTiling,
            tilingEnabled: tilingOptions.enabled,
            tiledMarkerIds: &localTiledMarkerIds,
            addedTracker: addedTracker,
            shouldTile: { [shouldTileAll] _ in shouldTileAll }
        )
        tiledMarkerIds = localTiledMarkerIds
        MCLog.marker("MapKitMarkerController.add ingest done tiledDataChanged=\(result.tiledDataChanged) hasTiledMarkers=\(result.hasTiledMarkers) tiledCount=\(tiledMarkerIds.count)")

        if result.tiledDataChanged, let tileRenderer {
            tileRenderer.invalidate()
            tileVersion += 1
            updateTileOverlay(hasTiledMarkers: result.hasTiledMarkers)
        }

        // The newly tiled markers are on the map once their tile layer is.
        await addedTracker.admitAndNotify(result.tiledAdded)
    }

    private func refreshTileLayerIfNeeded() {
        guard !tiledMarkerIds.isEmpty else { return }
        let server = TileServerRegistry.get()
        guard server.baseUrl != lastServerBaseUrl else { return }
        MCLog.marker("MapKitMarkerController.refreshTileLayerIfNeeded serverRestarted oldUrl=\(lastServerBaseUrl) newUrl=\(server.baseUrl)")
        updateTileOverlay(hasTiledMarkers: true)
    }

    private func updateTileOverlay(hasTiledMarkers: Bool) {
        MCLog.marker("MapKitMarkerController.updateTileOverlay hasTiledMarkers=\(hasTiledMarkers) mapView=\(mapView != nil) routeId=\(tileRouteId ?? "nil")")
        if let old = tileOverlay {
            mapView?.removeOverlay(old)
            tileOverlay = nil
        }

        guard hasTiledMarkers, let mapView, let routeId = tileRouteId, let tileRenderer else { return }

        let server = TileServerRegistry.get()
        lastServerBaseUrl = server.baseUrl
        let urlTemplate = server.urlTemplate(
            routeId: routeId,
            tileSize: tileRenderer.tileSize,
            // 版は URL に入れる。同じ URL のままだと地図は描画済みのタイルを取り直さない。
            cacheKey: "v\(tileVersion)"
        )
        MCLog.marker("MapKitMarkerController.updateTileOverlay addOverlay urlTemplate=\(urlTemplate) tileSize=\(tileRenderer.tileSize)")
        // MKTileOverlay.tileSize=256 ensures MapKit requests tiles at the correct zoom level.
        // The server returns retinaAwareTileSize images for Retina sharpness.
        let overlay = MarkerTileOverlay(urlTemplate: urlTemplate, tileSize: 256)
        // マーカーのタイルはマーカーと同じ帯（オーバーレイの中では一番上）。
        MapKitOverlayStacking.add(overlay, OverlayStackKey(.marker), to: mapView)
        tileOverlay = overlay
    }

    /// Hit-test tiled markers at the given screen point (pts). Returns true if a clickable marker was found.
    func handleTiledMarkerTap(at screenPoint: CGPoint) -> Bool {
        MCLog.marker("MapKitMarkerController.handleTiledMarkerTap point=\(screenPoint) tiledCount=\(tiledMarkerIds.count)")
        guard !tiledMarkerIds.isEmpty, let mapView else { return false }
        // 選び方はコアの MarkerHitTest.pick と同じ。指の下にアイコン（ラベル込み）が描かれている
        // マーカーを、アンカーの近い別のマーカーより優先する。
        let candidates = tiledMarkerIds.compactMap { markerManager.getEntity($0)?.state }.filter(\.clickable)
        let bestState = MarkerHitTest.pick(
            touchScreen: screenPoint,
            candidates: candidates,
            state: { $0 },
            project: {
                mapView.convert(
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude),
                    toPointTo: mapView
                )
            }
        )

        if let state = bestState {
            MCLog.marker("MapKitMarkerController.handleTiledMarkerTap hit id=\(state.id)")
            dispatchClick(state: state)
            return true
        }
        MCLog.marker("MapKitMarkerController.handleTiledMarkerTap miss")
        return false
    }

    func tileOverlayRenderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        guard let tileOverlay = overlay as? MarkerTileOverlay, tileOverlay === self.tileOverlay else { return nil }
        let renderer = MKTileOverlayRenderer(tileOverlay: tileOverlay)
        return renderer
    }

    func unbind() {
        markerStatesById.removeAll()
        if let old = tileOverlay {
            mapView?.removeOverlay(old)
            tileOverlay = nil
        }
        if let routeId = tileRouteId {
            TileServerRegistry.get().unregister(routeId: routeId)
        }
        tileRenderer = nil
        tileRouteId = nil
        tiledMarkerIds.removeAll()
        renderer.unbind()
        mapView = nil
        destroy()
    }
}

// Simple MKTileOverlay that fetches from the local tile server URL template.
final class MarkerTileOverlay: MKTileOverlay {
    init(urlTemplate: String, tileSize: Int) {
        super.init(urlTemplate: urlTemplate)
        self.tileSize = CGSize(width: tileSize, height: tileSize)
        self.minimumZ = 0
        self.maximumZ = 22
        self.canReplaceMapContent = false
    }

    override var boundingMapRect: MKMapRect { MKMapRect.world }

    override func url(forTilePath path: MKTileOverlayPath) -> URL {
        MCLog.marker("MarkerTileOverlay.url z=\(path.z) x=\(path.x) y=\(path.y) scale=\(path.contentScaleFactor)")
        let base = super.url(forTilePath: path).absoluteString
        return URL(string: base) ?? URL(string: "about:blank")!
    }
}
