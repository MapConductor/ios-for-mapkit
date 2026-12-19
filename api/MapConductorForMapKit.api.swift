import Combine
import CoreGraphics
import CoreLocation
import Foundation
import MapConductorCore
import MapKit
import QuartzCore
import Swift
import SwiftUI
import UIKit
import _Concurrency
import _MapKit_SwiftUI
import _StringProcessing
import _SwiftConcurrencyShims
extension MapConductorFoundation::MapCameraPosition {
  final public func toMKMapCamera(on mapView: MapKit::MKMapView? = nil) -> MapKit::MKMapCamera
}
extension MapKit::MKMapView {
  @_Concurrency::MainActor @preconcurrency public func toMapCameraPosition(logicalTiltHint: Swift::Double? = nil, visibleRegion: MapConductorFoundation::VisibleRegion? = nil) -> MapConductorFoundation::MapCameraPosition
}
public protocol MapKitMapDesignTypeProtocol : MapConductorFoundation::MapDesignTypeProtocol where Self.Identifier == MapKit::MKMapType {
}
public typealias MapKitMapDesignType = any MapConductorForMapKit::MapKitMapDesignTypeProtocol
public struct MapKitMapDesign : MapConductorForMapKit::MapKitMapDesignTypeProtocol, Swift::Hashable {
  public let id: MapKit::MKMapType
  public let attributionRules: [MapConductorFoundation::AttributionRule]
  public init(id: MapKit::MKMapType, attributionRules: [MapConductorFoundation::AttributionRule] = [])
  public func getValue() -> MapKit::MKMapType
  public static let Standard: MapConductorForMapKit::MapKitMapDesign
  public static let Satellite: MapConductorForMapKit::MapKitMapDesign
  public static let Hybrid: MapConductorForMapKit::MapKitMapDesign
  public static let SatelliteFlyover: MapConductorForMapKit::MapKitMapDesign
  public static let HybridFlyover: MapConductorForMapKit::MapKitMapDesign
  public static let MutedStandard: MapConductorForMapKit::MapKitMapDesign
  public static func Create(id: MapKit::MKMapType) -> MapConductorForMapKit::MapKitMapDesign
  public static func toMapDesignType(id: MapKit::MKMapType) -> MapConductorForMapKit::MapKitMapDesignType
  public static func == (a: MapConductorForMapKit::MapKitMapDesign, b: MapConductorForMapKit::MapKitMapDesign) -> Swift::Bool
  public typealias Identifier = MapKit::MKMapType
  public func hash(into hasher: inout Swift::Hasher)
  public var hashValue: Swift::Int {
    get
  }
}
@_Concurrency::MainActor @preconcurrency public struct MapKitMapView : SwiftUICore::View {
  @_Concurrency::MainActor @preconcurrency public init(state: MapConductorForMapKit::MapKitViewState, cameraRestriction: MapConductorFoundation::CameraRestriction? = nil, onMapLoaded: MapConductorFoundation::OnMapLoadedHandler<MapConductorForMapKit::MapKitViewState>? = nil, onMapClick: MapConductorFoundation::OnMapEventHandler? = nil, onMapLongClick: MapConductorFoundation::OnMapEventHandler? = nil, onCameraMoveStart: MapConductorFoundation::OnCameraMoveHandler? = nil, onCameraMove: MapConductorFoundation::OnCameraMoveHandler? = nil, onCameraMoveEnd: MapConductorFoundation::OnCameraMoveHandler? = nil, sdkInitialize: (() -> Swift::Void)? = nil, style: (any MapConductorFoundation::MapViewStyle)? = nil, onStyleDiagnostics: (([Swift::String]) -> Swift::Void)? = nil, @MapConductorSwiftUI::MapViewContentBuilder content: @escaping () -> MapConductorSwiftUI::MapViewContent = { MapViewContent() })
  @_Concurrency::MainActor @preconcurrency public var body: some SwiftUICore::View {
    get
  }
  public typealias Body = @_opaqueReturnTypeOf("$s015MapConductorForA3Kit0adA4ViewV4bodyQrvp", 0) __
}
public typealias MapKitActualMarker = MapKit::MKPointAnnotation
public typealias MapKitActualPolyline = MapKit::MKPolyline
public typealias MapKitActualCircle = MapKit::MKCircle
public typealias MapKitActualPolygon = MapKit::MKPolygon
final public class MapKitViewState : MapConductorFoundation::MapViewState<MapConductorForMapKit::MapKitMapDesignType> {
  final public var mapViewHolder: MapConductorForMapKit::MapKitViewHolder? {
    get
  }
  override final public var mapDesignType: MapConductorForMapKit::MapKitMapDesignType {
    get
    set
  }
  public init(id: Swift::String, mapDesignType: MapConductorForMapKit::MapKitMapDesignType = MapKitMapDesign.Standard, cameraPosition: MapConductorFoundation::MapCameraPosition = .Default, uiSettings: MapConductorFoundation::MapUISettings = MapUISettings())
  convenience public init(mapDesignType: MapConductorForMapKit::MapKitMapDesignType = MapKitMapDesign.Standard, cameraPosition: MapConductorFoundation::MapCameraPosition = .Default, uiSettings: MapConductorFoundation::MapUISettings = MapUISettings())
  override final public func getMapViewHolder() -> MapConductorFoundation::AnyMapViewHolder?
  @objc deinit
}
public class MapKitZoomAltitudeConverter : MapConductorFoundation::WebMercatorZoomAltitudeConverter {
  public init(zoom0Altitude: Swift::Double = AbstractZoomAltitudeConverter.defaultZoom0Altitude)
  @objc deinit
}
@_hasMissingDesignatedInitializers final public class MapKitViewHolder : MapConductorFoundation::MapViewHolderProtocol {
  final public let mapView: MapKit::MKMapView
  final public let map: MapKit::MKMapView
  final public func toScreenOffset(position: any MapConductorFoundation::GeoPointProtocol) -> CoreFoundation::CGPoint?
  final public func fromScreenOffsetSync(offset: CoreFoundation::CGPoint) -> MapConductorFoundation::GeoPoint?
  public typealias ActualMap = MapKit::MKMapView
  public typealias ActualMapView = MapKit::MKMapView
  @objc deinit
}
extension MapConductorForMapKit::MapKitMapView : Swift::Sendable {}
