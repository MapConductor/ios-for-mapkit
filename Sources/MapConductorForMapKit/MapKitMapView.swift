import Combine
import MapKit
@_spi(MapConductorDriver) import MapConductorCore
import QuartzCore
import SwiftUI
import UIKit

public struct MapKitMapView: View {
    @ObservedObject private var state: MapKitViewState
    private let handlers: MapViewHandlers<MapKitViewState>
    private let cameraRestriction: CameraRestriction?
    private let style: MapViewStyle?
    private let onStyleDiagnostics: (([String]) -> Void)?
    private let content: () -> MapViewContent

    public init(
        state: MapKitViewState,
        cameraRestriction: CameraRestriction? = nil,
        onMapLoaded: OnMapLoadedHandler<MapKitViewState>? = nil,
        onMapClick: OnMapEventHandler? = nil,
        onMapLongClick: OnMapEventHandler? = nil,
        onCameraMoveStart: OnCameraMoveHandler? = nil,
        onCameraMove: OnCameraMoveHandler? = nil,
        onCameraMoveEnd: OnCameraMoveHandler? = nil,
        sdkInitialize: (() -> Void)? = nil,
        /// How the map looks, when the app states it rather than naming a
        /// design. `MapConductorVectorStyle` builds one; what happens
        /// underneath depends on this backend and the app does not have to
        /// know.
        style: MapViewStyle? = nil,
        onStyleDiagnostics: (([String]) -> Void)? = nil,
        @MapViewContentBuilder content: @escaping () -> MapViewContent = { MapViewContent() }
    ) {
        self.state = state
        self.cameraRestriction = cameraRestriction
        self.style = style
        self.onStyleDiagnostics = onStyleDiagnostics
        self.handlers = MapViewHandlers(
            onMapLoaded: onMapLoaded,
            onMapClick: onMapClick,
            onMapLongClick: onMapLongClick,
            onCameraMoveStart: onCameraMoveStart,
            onCameraMove: onCameraMove,
            onCameraMoveEnd: onCameraMoveEnd,
            sdkInitialize: sdkInitialize
        )
        self.content = content
    }

    public var body: some View {
        // The provider's registry is in scope only while content is being assembled —
        // the same window in which Compose provides `LocalMapServiceRegistry` around the
        // content lambda. Bracketing the pass lets a removed plugin be noticed.
        let support = state.serviceRegistry.get(MarkerRenderingSupportKey.self)
        support?.beginContentPass()
        let mapContent = MapServiceRegistryScope.with(state.serviceRegistry) { content() }
        support?.endContentPass()
        return MapViewBase(
            attributionRules: state.mapDesignType.attributionRules,
            camera: state.cameraPosition,
            content: mapContent
        ) {
            MapKitMapViewRepresentable(
                state: state,
                cameraRestriction: cameraRestriction,
                handlers: handlers,
                style: style,
                onStyleDiagnostics: onStyleDiagnostics,
                content: mapContent
            )
        }
    }
}

private struct MapKitMapViewRepresentable: UIViewRepresentable {
    @ObservedObject var state: MapKitViewState
    let cameraRestriction: CameraRestriction?
    let handlers: MapViewHandlers<MapKitViewState>
    let style: MapViewStyle?
    let onStyleDiagnostics: (([String]) -> Void)?
    let content: MapViewContent

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state, handlers: handlers)
    }

    func makeUIView(context: Context) -> MapHostView<MKMapView> {
        if let sdkInitialize = handlers.sdkInitialize {
            Coordinator.runOnce(sdkInitialize)
        }

        let mapView = MKMapView(frame: .zero)
        mapView.mapType = state.mapDesignType.getValue()
        mapView.isScrollEnabled = state.uiSettings.scrollGesture
        mapView.isZoomEnabled = state.uiSettings.zoomGesture
        mapView.isRotateEnabled = state.uiSettings.rotateGesture
        mapView.isPitchEnabled = state.uiSettings.tiltGesture
        mapView.delegate = context.coordinator

        // Use the extension method to properly set camera with tilt and bearing
        let camera = state.cameraPosition.toMKMapCamera(on: mapView)
        mapView.setCamera(camera, animated: false)

        let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleMapTap(_:)))
        tapGesture.cancelsTouchesInView = false
        mapView.addGestureRecognizer(tapGesture)

        let longPressGesture = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleMapLongPress(_:))
        )
        longPressGesture.cancelsTouchesInView = false
        mapView.addGestureRecognizer(longPressGesture)

        // The bubbles go over the map as a sibling, not inside it: see MapHostView.
        let host = MapHostView(map: mapView, coordinator: context.coordinator)
        context.coordinator.mapView = mapView
        context.coordinator.bind(state: state, mapView: mapView)
        context.coordinator.applyCameraRestriction(cameraRestriction)
        MCLog.map("MapKitMapView.makeUIView updateContent markers=\(content.markers.count) bubbles=\(content.infoBubbles.count)")
        context.coordinator.updateContent(content)
        context.coordinator.updateInfoBubbleLayouts()
        return host
    }

    func updateUIView(_ host: MapHostView<MKMapView>, context: Context) {
        let uiView = host.map
        // Every evaluation of the app's `body` lands here; most calls do
        // nothing. See `MapViewStyleHost.apply`.
        context.coordinator.applyStyle(style, onDiagnostics: onStyleDiagnostics)
        // 制限値が変わったときだけ再適用する。
        context.coordinator.applyCameraRestriction(cameraRestriction)
        uiView.mapType = state.mapDesignType.getValue()
        // ジェスチャはここ（updateUIView）で直接適用する。SwiftUI の同期フックは常に
        // ネイティブビューを持っているのに対し、コントローラはまだ生成されていない／
        // まだ mapView を保持していないことがあり、その場合に設定が落ちる（実機の
        // UISettingsUITests が MapLibre/MapTiler/Mapbox で検出）。
        // コントローラ側の `applyUISettings` は android-sdk と同じ API を提供するための
        // 命令的な入口で、同じ値を同じネイティブプロパティへ書く。
        uiView.isScrollEnabled = state.uiSettings.scrollGesture
        uiView.isZoomEnabled = state.uiSettings.zoomGesture
        uiView.isRotateEnabled = state.uiSettings.rotateGesture
        uiView.isPitchEnabled = state.uiSettings.tiltGesture
        MCLog.map("MapKitMapView.updateUIView updateContent markers=\(content.markers.count) bubbles=\(content.infoBubbles.count)")
        context.coordinator.updateContent(content)
        context.coordinator.updateInfoBubbleLayouts()
    }

    static func dismantleUIView(_ host: MapHostView<MKMapView>, coordinator: Coordinator) {
        coordinator.disposeStyle()
        coordinator.unbind()
        host.map.delegate = nil
    }

    private func altitudeFromZoom(_ zoom: Double, latitude: Double) -> CLLocationDistance {
        let earthCircumference: Double = 40075017.0
        let latitudeRadians = latitude * .pi / 180.0
        return earthCircumference * cos(latitudeRadians) / pow(2.0, zoom)
    }

    @MainActor
    final class Coordinator: MapViewCoordinatorBase<MapKitViewState>, MKMapViewDelegate {
        weak var mapView: MKMapView?
        // updateUIView から applyUISettings を呼ぶため private を外している。
        private(set) var controller: MapKitViewController?

        /// android-sdk の `cameraRestriction?.let { controller.setCameraRestriction(it) }` 相当。
        func applyCameraRestriction(_ restriction: CameraRestriction?) {
            applyCameraRestriction(restriction, to: controller)
        }
        private var markerController: MapKitMarkerController?
        private var infoBubbleCoordinator: InfoBubbleOverlayCoordinator?
        private var markerAnimationCoordinator: MarkerAnimationOverlayCoordinator?
        private var circleController: MapKitCircleController?
        private var polylineController: MapKitPolylineController?
        private var polygonController: MapKitPolygonController?
        private var hullPolygonController: MapKitPolygonController?
        private var rasterLayerController: MapKitRasterLayerController?
        private var groundImageController: MapKitGroundImageController?
        // Shared per-map collector model (parity with React/Android) for the
        // simple overlays. Markers keep their specialized path (info bubble +
        // tiling + strategy), so the marker collector is intentionally unused.
        private var binder: MapViewBinder?

        private var isRegionChanging = false
        private var cameraObserver: NSKeyValueObservation?

        private var draggingMarkerId: String?
        private weak var draggingAnnotationView: MKAnnotationView?
        private var dragDisplayLink: CADisplayLink?

        /// アイコンを持たないマーカーの絵。1 枚を使い回す（`DefaultMarkerIcon()` を毎回作ると
        /// そのたびに描き直しになる）。
        private let defaultBitmapIcon = DefaultMarkerIcon().toBitmapIcon()

        private lazy var strategyManager = StrategyMarkerManager<MKPointAnnotation, MapKitMarkerRenderer>(
            makeRenderer: { [weak self] strategy in
                guard let mapView = self?.mapView else { fatalError("mapView unavailable") }
                return MapKitMarkerRenderer(mapView: mapView, markerManager: strategy.markerManager)
            },
            currentCamera: { [weak self] in
                guard let self, let mapView = self.mapView else { return nil }
                return self.currentCameraPosition(from: mapView)
            }
        )
        private var strategyMarkerIcons: [String: BitmapIcon] = [:]

        func bind(state: MapKitViewState, mapView: MKMapView) {
            // Publish marker rendering as a map-scoped capability. Add-on modules resolve it
            // from the registry; this provider never learns that clustering exists.
            strategyManager.onMarkersChanged = { [weak self] markers in
                self?.strategyMarkerIcons = Dictionary(
                    uniqueKeysWithValues: markers.map {
                        ($0.id, ($0.icon ?? DefaultMarkerIcon()).toBitmapIcon())
                    }
                )
            }
            state.serviceRegistry.put(MarkerRenderingSupportKey.self, strategyManager)

            let controller = MapKitViewController(mapView: mapView)
            self.controller = controller
            state.setController(controller)
            // 拡張モジュール（ヒートマップ等）がオーバーレイコントローラを登録できるようにする。
            state.serviceRegistry.put(OverlayControllerRegistryKey.self, controller.overlayControllers)
            state.setMapViewHolder(controller.typedHolder)

            let markerController = MapKitMarkerController(mapView: mapView) { [weak self] id in
                // Info bubble position update callback
                self?.updateInfoBubblePosition(for: id)
            }
            self.markerController = markerController

            let infoBubbleCoordinator = InfoBubbleOverlayCoordinator(
                container: infoBubbleContainer,
                project: { [weak self] point in
                    guard let mapView = self?.mapView else { return nil }
                    let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                    return mapView.convert(coordinate, toPointTo: mapView)
                },
                projectionGate: screenProjectionGate(feature: "InfoBubble"),
                resolveMarkerStateForIcon: { [weak markerController] id, bubbleMarker in
                    markerController?.getMarkerState(for: id) ?? bubbleMarker
                },
                iconMetrics: { [weak markerController] markerState in
                    let icon = markerController?.getIcon(for: markerState) ?? (markerState.icon ?? DefaultMarkerIcon()).toBitmapIcon()
                    return MarkerIconMetrics(size: icon.size, anchor: icon.anchor, infoAnchor: icon.infoAnchor)
                }
            )
            self.infoBubbleCoordinator = infoBubbleCoordinator

            let circleController = MapKitCircleController(mapView: mapView)
            self.circleController = circleController

            let polylineController = MapKitPolylineController(mapView: mapView)
            self.polylineController = polylineController

            let polygonController = MapKitPolygonController(mapView: mapView)
            self.polygonController = polygonController
            self.hullPolygonController = MapKitPolygonController(mapView: mapView)

            let rasterLayerController = MapKitRasterLayerController(mapView: mapView)
            self.rasterLayerController = rasterLayerController
            // Many polygons are drawn into raster tiles and shown as one raster
            // layer; taps still resolve against the original shapes.
            let polygonTiler = PolygonTiler()
            polygonTiler.onTemplate = { [weak rasterLayerController] template, tileSize in
                if let template {
                    await rasterLayerController?.upsert(state: PolygonTiler.rasterLayerState(template: template, tileSize: tileSize))
                } else {
                    await rasterLayerController?.removeById(PolygonTiler.layerId)
                }
            }
            polygonController.tiler = polygonTiler
            // Many polylines likewise, in their own raster layer in the polyline band
            // (under the natively drawn polylines); taps still resolve against the original lines.
            let polylineTiler = PolylineTiler()
            polylineTiler.onTemplate = { [weak rasterLayerController] template, tileSize in
                if let template {
                    await rasterLayerController?.upsert(state: PolylineTiler.rasterLayerState(template: template, tileSize: tileSize))
                } else {
                    await rasterLayerController?.removeById(PolylineTiler.layerId)
                }
            }
            polylineController.tiler = polylineTiler
            let circleTiler = CircleTiler()
            circleTiler.onTemplate = { [weak rasterLayerController] template, tileSize in
                if let template {
                    await rasterLayerController?.upsert(state: CircleTiler.rasterLayerState(template: template, tileSize: tileSize))
                } else {
                    await rasterLayerController?.removeById(CircleTiler.layerId)
                }
            }
            circleController.tiler = circleTiler

            let groundImageController = MapKitGroundImageController(mapView: mapView)
            self.groundImageController = groundImageController

            // Route the simple overlays through the shared collector so each
            // controller subscribes to one source of truth instead of the map
            // host re-diffing arrays every render.
            // クリックカスケードとスロット解決がここから kind で引く。
            // **登録を忘れるとタップに反応しなくなる。**
            controller.registerOverlayController(markerController)
            controller.registerOverlayController(circleController)
            controller.registerOverlayController(polylineController)
            controller.registerOverlayController(polygonController)
            controller.registerOverlayController(groundImageController)
            controller.registerOverlayController(rasterLayerController)
            controller.clearOverlaysHandler = { [weak self] in await self?.clearOverlays() }

            let binder = MapViewBinder()
            self.binder = binder
            // Screen-space marker animation layer: shares the info-bubble
            // container (inserted below the bubbles) and the map projection.
            markerAnimationCoordinator = MarkerAnimationOverlayCoordinator(
                container: infoBubbleContainer,
                project: { [weak self] point in
                    guard let mapView = self?.mapView else { return nil }
                    let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                    let p = mapView.convert(coordinate, toPointTo: mapView)
                    return (p.x.isFinite && p.y.isFinite) ? p : nil
                },
                projectionGate: screenProjectionGate(feature: "marker animation overlay"),
                store: binder.scope.markerAnimations
            )
            binder.bindOverlays(
                markers: OverlaySink(markerController),
                circles: OverlaySink(circleController),
                polylines: OverlaySink(polylineController),
                polygons: OverlaySink(polygonController),
                groundImages: OverlaySink(groundImageController),
                rasterLayers: OverlaySink(rasterLayerController),
                infoBubbles: infoBubbleCoordinator,
                markerAnimations: { [weak markerController] in markerController?.renderer.animationOverlay = $0 }
            )
            // Observe camera changes to detect tilt and bearing updates
            // This captures changes that regionDidChange might miss
            cameraObserver = mapView.observe(\.camera, options: [.old, .new]) { [weak self] observedMapView, change in
                guard let self = self else { return }
                // Check if camera actually changed (not just the same notification)
                if let oldCamera = change.oldValue, let newCamera = change.newValue {
                    let headingChanged = abs(oldCamera.heading - newCamera.heading) > 0.01
                    let pitchChanged = abs(oldCamera.pitch - newCamera.pitch) > 0.01

                    // If tilt or bearing changed, update immediately
                    if headingChanged || pitchChanged {
                        let camera = self.currentCameraPosition(from: observedMapView)
                        self.state.updateCameraPosition(camera)
                        self.controller?.notifyCameraMoveEnd(camera)
                        self.onCameraMoveEnd?(camera)
                        self.updateInfoBubbleLayouts()
                    }
                }
            }
        }

        /// android-sdk の `clearOverlays()` と同じく、各オーバーレイのコントローラを空にする。
        /// `controller.clearOverlaysHandler` から呼ばれる。
        func clearOverlays() async {
            await markerController?.clear()
            await polylineController?.clear()
            await polygonController?.clear()
            await groundImageController?.clear()
            await circleController?.clear()
            await rasterLayerController?.clear()
            // strategy（クラスタリングなど）が描いたマーカーも消す。
            await state.serviceRegistry.clearMarkerRendering()
        }

        func unbind() {
            // 登録した capability を取り下げる。レジストリの持ち主は state で、ビューより長生きするため、
            // ここで外さないと破棄済みのコントローラを掴んだまま残る。
            state.serviceRegistry.removeProviderRegistrations()
            stopDragTracking()
            cameraObserver?.invalidate()
            cameraObserver = nil
            // 登録済みオーバーレイコントローラ（拡張モジュール含む）を破棄する。
            controller?.destroy()
            state.setController(nil)
            state.setMapViewHolder(nil)
            controller = nil
            markerController?.unbind()
            // Finishes the running marker animations and takes the bubbles off.
            binder?.unbindOverlays()
            binder = nil
            markerAnimationCoordinator?.unbind()
            markerAnimationCoordinator = nil
            infoBubbleCoordinator = nil
            markerController = nil
            circleController?.unbind()
            circleController = nil
            polylineController?.unbind()
            polylineController = nil
            polygonController?.unbind()
            polygonController = nil
            hullPolygonController?.unbind()
            hullPolygonController = nil
            rasterLayerController?.unbind()
            rasterLayerController = nil
            groundImageController?.unbind()
            groundImageController = nil

            strategyMarkerIcons.removeAll()
            strategyManager.clear()
        }

        func updateContent(_ content: MapViewContent) {
            MCLog.map("MapKitMapView.updateContent markers=\(content.markers.count) circles=\(content.circles.count) polylines=\(content.polylines.count) polygons=\(content.polygons.count)")
            if let mapView {
                polylineController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))
                circleController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))
            }

            // マーカーは門番（MarkerListIdentity、binder の apply の入口）を通るものだけを触る。
            // ここで全マーカーのアイコンや辞書を作ると、同じ一覧の再送でも body の評価ごとに
            // 14.4 万本ぶん（@Published の icon の読み出しと、アイコンを持たないマーカーの
            // 描き直し）が走り、門番が意味を失う。アイコンは `mapView(_:viewFor:)` が
            // その場で state から引き、追加直後の state はコントローラが同期的に持っている。
            binder?.apply(content)
            markerController?.tilingOptions = binder?.scope.markerTilingOptions ?? .Default
            markerController?.refreshTilesIfServerMoved()
            polygonController?.tiler?.refreshIfServerMoved()
            if polylineController?.tiler?.setOptions(binder?.scope.polylineTilingOptions ?? .Default) == true { binder?.scope.polylineCollector.flush() }
            if circleController?.tiler?.setOptions(binder?.scope.circleTilingOptions ?? .Default) == true { binder?.scope.circleCollector.flush() }
            polylineController?.tiler?.refreshIfServerMoved()
            circleController?.tiler?.refreshIfServerMoved()
            for handler in content.polygonSyncHandlers {
                let hullController = hullPolygonController
                handler.bindPolygonSync { [weak hullController] states in
                    await hullController?.add(data: states)
                }
            }
        }

        // MARK: - MKMapViewDelegate

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            guard !isRegionChanging else { return }
            isRegionChanging = true
            let camera = currentCameraPosition(from: mapView)
            polylineController?.setCurrentCameraPosition(camera)
            circleController?.setCurrentCameraPosition(camera)
            controller?.notifyCameraMoveStart(camera)
            onCameraMoveStart?(camera)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            guard isRegionChanging else { return }
            let raw = mapView.toMapCameraPosition(logicalTiltHint: controller?.lastLogicalTilt)
            let camera = controller?.reportedCamera(raw, mapView: mapView) ?? raw
            state.updateCameraPosition(camera)
            polylineController?.setCurrentCameraPosition(camera)
            circleController?.setCurrentCameraPosition(camera)
            controller?.notifyCameraMove(camera)
            onCameraMove?(camera)
            Task { [weak self] in
                guard let self else { return }
                await self.strategyManager.onCameraChanged(camera)
            }
            updateInfoBubbleLayouts()
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let camera = currentCameraPosition(from: mapView)
            // 範囲・ズーム制限に違反していれば矩形内へ引き戻す。再適用すると
            // regionDidChange が再発火し、そこでは補正不要になり通常フローへ進む。
            // android-sdk と同じく、補正した回は state 更新もコールバックも行わないので、
            // アプリ側が範囲外のカメラを観測することはない。
            if controller?.applyCameraRestrictionCorrectionIfNeeded(camera) == true { return }
            state.updateCameraPosition(camera)
            polylineController?.setCurrentCameraPosition(camera)
            circleController?.setCurrentCameraPosition(camera)
            controller?.notifyCameraMoveEnd(camera)
            onCameraMoveEnd?(camera)
            Task { [weak self] in
                guard let self else { return }
                await self.strategyManager.onCameraChanged(camera)
            }
            updateInfoBubbleLayouts()
            isRegionChanging = false

            performMapLoadedOnce {
                controller?.notifyMapInitialized()
                onMapLoaded?(state)
            }
        }

        @objc func handleMapTap(_ recognizer: UITapGestureRecognizer) {
            guard let mapView = mapView, recognizer.state == .ended else { return }
            let point = recognizer.location(in: mapView)
            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)

            // Ensure polyline hit-testing uses the current zoom even if no region-change callbacks have fired yet.
            polylineController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))
            circleController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))

            // If the user tapped a marker/annotation view, do not also fire map click.
            // (A tap gesture recognizer attached to MKMapView can still recognize taps on subviews.)
            if let hitView = mapView.hitTest(point, with: nil) {
                var view: UIView? = hitView
                while let current = view {
                    if current is MKAnnotationView { return }
                    view = current.superview
                }
            }

            // Hit-test tiled markers (tile-rendered markers have no native annotation tap event).
            if markerController?.handleTiledMarkerTap(at: point) == true { return }

            // Hit-test overlays first (MapKit doesn't provide built-in overlay tap callbacks).
            // circle → groundImage → polyline → polygon の一本道。
            // 順序と先勝ちはコアの dispatchOverlayTap が持つ。
            // 移行前はここで groundImage → circle → polyline → polygon の独自順だった。
            let tapped = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
            if controller?.dispatchOverlayTap(position: tapped) == true { return }

            let geoPoint = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
            controller?.notifyMapClick(geoPoint)
            onMapClick?(geoPoint)
        }

        @objc func handleMapLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard let mapView = mapView, recognizer.state == .began else { return }
            let point = recognizer.location(in: mapView)

            if let hitView = mapView.hitTest(point, with: nil) {
                var view: UIView? = hitView
                while let current = view {
                    if current is MKAnnotationView { return }
                    view = current.superview
                }
            }

            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            let geoPoint = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
            controller?.notifyMapLongClick(geoPoint)
            onMapLongClick?(geoPoint)
        }

        // MARK: - Annotation Delegate Methods

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            // Allow MapKit to render the user location annotation.
            if annotation is MKUserLocation { return nil }

            guard let pointAnnotation = annotation as? MKPointAnnotation else {
                return nil
            }

            let mapConductorAnnotation = pointAnnotation as? MapConductorPointAnnotation
            let markerIdString = mapConductorAnnotation?.markerId ?? pointAnnotation.title ?? ""
            let markerState = markerController?.getMarkerState(for: markerIdString)
                ?? markerController?.syncedMarkerState(for: markerIdString)
                ?? strategyManager.controller?.markerManager.getEntity(markerIdString)?.state
                ?? mapConductorAnnotation?.markerState
            // アイコンは state の今の値から引く（`toBitmapIcon()` はアイコンごとに描いた絵を
            // 覚えているので軽い）。in-place で差し替えたアイコンも、ビューが作り直されたときに
            // 古い絵へ戻らない。
            let stateIcon = markerState.map { $0.icon?.toBitmapIcon() ?? defaultBitmapIcon }
            let fallbackIcon = mapConductorAnnotation?.initialBitmapIcon ?? strategyMarkerIcons[markerIdString]

            // If this isn't one of our markers, allow MapKit's default behavior.
            if markerState == nil, fallbackIcon == nil { return nil }

            // Avoid returning nil here; returning nil makes MapKit fall back to the default pin annotation.
            let resolvedIcon = stateIcon ?? fallbackIcon ?? defaultBitmapIcon

            let identifier = "MapKitMarker"
            let annotationView = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)

            annotationView.annotation = annotation
            if let markerState {
                if markerController?.getMarkerState(for: markerIdString) != nil
                    || markerController?.syncedMarkerState(for: markerIdString) != nil {
                    markerController?.renderer.configureAnnotationView(annotationView, for: markerState, bitmapIcon: resolvedIcon)
                } else {
                    strategyManager.renderer?.configureAnnotationView(annotationView, for: markerState, bitmapIcon: resolvedIcon)
                }
            } else {
                annotationView.image = resolvedIcon.bitmap
                annotationView.isDraggable = false
                annotationView.canShowCallout = false
                annotationView.isEnabled = true
                annotationView.centerOffset = CGPoint(
                    x: (resolvedIcon.anchor.x - 0.5) * resolvedIcon.bitmap.size.width,
                    y: -(resolvedIcon.anchor.y - 0.5) * resolvedIcon.bitmap.size.height
                )
                annotationView.alpha = 1
                // 使い回したビューに前のマーカーの順位を残さない。
                annotationView.zPriority = .defaultUnselected
            }

            return annotationView
        }

        func mapViewDidFinishLoadingMap(_ mapView: MKMapView) {
            updateInfoBubbleLayouts()
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let pointAnnotation = view.annotation as? MKPointAnnotation,
                  let markerId = pointAnnotation.title,
                  let markerState = markerController?.getMarkerState(for: markerId)
                    ?? markerController?.syncedMarkerState(for: markerId)
                    ?? strategyManager.controller?.markerManager.getEntity(markerId)?.state else {
                return
            }

            if markerState.clickable {
                // Trigger onClick callback
                markerState.onClick?(markerState)
            }

            // For draggable markers, keep selection to allow drag gesture
            // For non-draggable markers, deselect immediately
            if !markerState.draggable {
                mapView.deselectAnnotation(view.annotation, animated: false)
            }
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, didChange newState: MKAnnotationView.DragState, fromOldState oldState: MKAnnotationView.DragState) {
            guard let pointAnnotation = view.annotation as? MKPointAnnotation,
                  let markerId = pointAnnotation.title,
                  let markerState = markerController?.getMarkerState(for: markerId)
                    ?? markerController?.syncedMarkerState(for: markerId) else {
                return
            }

            switch newState {
            case .starting:
                markerState.onDragStart?(markerState)
                startDragTracking(markerId: markerState.id, annotationView: view)
            case .dragging:
                // Drag updates are handled by CADisplayLink in startDragTracking().
                startDragTracking(markerId: markerState.id, annotationView: view)
            case .ending, .canceling:
                // Ensure final location is reflected in both marker state and bubble position.
                let coordinate = coordinateForAnnotationView(view, in: mapView)
                markerState.position = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
                markerState.onDragEnd?(markerState)
                updateInfoBubblePosition(for: markerState.id)
                // Deselect after drag ends
                mapView.deselectAnnotation(view.annotation, animated: false)
                stopDragTracking()
            case .none:
                stopDragTracking()
                break
            @unknown default:
                stopDragTracking()
                break
            }
        }

        // MARK: - Overlay Delegate Methods

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            // Marker tile overlay (tiling optimization)
            if let renderer = markerController?.tileOverlayRenderer(for: overlay) {
                return renderer
            }
            // Handle raster tile overlays first to ensure they always get an MKTileOverlayRenderer.
            // (If MapKit caches a default renderer once, it may not re-query later.)
            if let tileOverlay = overlay as? MKTileOverlay {
                return rasterLayerController?.renderer.renderer(for: tileOverlay) ?? MKTileOverlayRenderer(tileOverlay: tileOverlay)
            }
            // Check if it's a ground image overlay
            if let renderer = groundImageController?.renderer.renderer(for: overlay) {
                return renderer
            }
            // Check if it's a raster layer overlay (tile overlay)
            if let renderer = rasterLayerController?.renderer.renderer(for: overlay) {
                return renderer
            }
            // Check if it's a circle overlay
            if let renderer = circleController?.renderer.renderer(for: overlay) {
                return renderer
            }
            // Check if it's a polyline overlay
            if let renderer = polylineController?.renderer.renderer(for: overlay) {
                return renderer
            }
            // Check if it's a polygon overlay
            if let renderer = polygonController?.renderer.renderer(for: overlay) {
                return renderer
            }
            // Check if it's a cluster debug hull polygon overlay
            if let renderer = hullPolygonController?.renderer.renderer(for: overlay) {
                return renderer
            }
            // Default renderer
            return MKOverlayRenderer(overlay: overlay)
        }

        // MARK: - Helper Methods

        private func coordinateForAnnotationView(_ view: MKAnnotationView, in mapView: MKMapView) -> CLLocationCoordinate2D {
            // centerOffset is the offset from the map coordinate point to the view center.
            let anchorPoint = CGPoint(
                x: view.center.x - view.centerOffset.x,
                y: view.center.y - view.centerOffset.y
            )
            return mapView.convert(anchorPoint, toCoordinateFrom: mapView)
        }
        
        private func startDragTracking(markerId: String, annotationView: MKAnnotationView) {
            draggingMarkerId = markerId
            draggingAnnotationView = annotationView
            guard dragDisplayLink == nil else { return }
            let displayLink = CADisplayLink(target: self, selector: #selector(stepDragTracking(_:)))
            dragDisplayLink = displayLink
            displayLink.add(to: .main, forMode: .common)
        }

        private func stopDragTracking() {
            dragDisplayLink?.invalidate()
            dragDisplayLink = nil
            draggingMarkerId = nil
            draggingAnnotationView = nil
        }

        @objc private func stepDragTracking(_ displayLink: CADisplayLink) {
            guard let id = draggingMarkerId,
                  let mapView,
                  let annotationView = draggingAnnotationView else {
                        stopDragTracking()
                        return
                    }

            // During interactive dragging, MapKit moves the annotation view continuously, but the annotation's
            // coordinate may not update until the drag ends. Track the view position (coordinate point) instead.
            let coordinatePoint = CGPoint(
                x: annotationView.center.x - annotationView.centerOffset.x,
                y: annotationView.center.y - annotationView.centerOffset.y
            )
            infoBubbleCoordinator?.updateInfoBubblePosition(for: id, screenPoint: coordinatePoint)

            if let markerState = markerController?.getMarkerState(for: id) {
                let coordinate = mapView.convert(coordinatePoint, toCoordinateFrom: mapView)
                markerState.position = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
                markerState.onDrag?(markerState)
            }
        }

        private func currentCameraPosition(from mapView: MKMapView) -> MapConductorCore.MapCameraPosition {
            // Calculate visible region bounds
            let visibleRect = mapView.visibleMapRect
            let neMapPoint = MKMapPoint(x: visibleRect.maxX, y: visibleRect.minY)
            let swMapPoint = MKMapPoint(x: visibleRect.minX, y: visibleRect.maxY)
            let neCoordinate = neMapPoint.coordinate
            let swCoordinate = swMapPoint.coordinate

            let bounds = GeoRectBounds(
                southWest: GeoPoint(
                    latitude: swCoordinate.latitude,
                    longitude: swCoordinate.longitude,
                    altitude: 0
                ),
                northEast: GeoPoint(
                    latitude: neCoordinate.latitude,
                    longitude: neCoordinate.longitude,
                    altitude: 0
                )
            )

            let visibleRegion = VisibleRegion(
                bounds: bounds,
                nearLeft: geoPoint(at: CGPoint(x: 0, y: mapView.bounds.maxY), mapView: mapView),
                nearRight: geoPoint(at: CGPoint(x: mapView.bounds.maxX, y: mapView.bounds.maxY), mapView: mapView),
                farLeft: geoPoint(at: CGPoint(x: 0, y: 0), mapView: mapView),
                farRight: geoPoint(at: CGPoint(x: mapView.bounds.maxX, y: 0), mapView: mapView)
            )

            let raw = mapView.toMapCameraPosition(
                logicalTiltHint: controller?.lastLogicalTilt,
                visibleRegion: visibleRegion
            )
            return controller?.reportedCamera(raw, mapView: mapView) ?? raw
        }

        private func geoPoint(at point: CGPoint, mapView: MKMapView) -> GeoPoint? {
            guard !mapView.bounds.isEmpty else { return nil }
            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            return GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
        }

        fileprivate func updateInfoBubbleLayouts() {
            infoBubbleCoordinator?.updateAllLayouts()
        }

        private func updateInfoBubblePosition(for id: String) {
            infoBubbleCoordinator?.updateInfoBubblePosition(for: id)
        }
    }
}
