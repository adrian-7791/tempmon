import WidgetKit
import SwiftUI
import ActivityKit

let mLight = Color(red: 0.29, green: 0.62, blue: 0.84)
let mBlue = Color(red: 0.21, green: 0.19, blue: 0.54)
let mRed = Color(red: 0.84, green: 0.23, blue: 0.22)

struct TempMonLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: OBDAttributes.self) { context in
            HStack(spacing: 24) {
                HStack(spacing: 8) {
                    Image(systemName: "thermometer.medium").foregroundColor(mLight)
                    Text(context.state.coolant < 0 ? "--" : "\(context.state.coolant)°")
                        .font(.title2.bold()).foregroundColor(.white)
                }
                HStack(spacing: 8) {
                    Image(systemName: "bolt.car.fill").foregroundColor(.green)
                    Text(context.state.voltage.map { String(format: "%.1fV", $0) } ?? "--")
                        .font(.title2.bold()).foregroundColor(.white)
                }
            }
            .padding(14)
            .activityBackgroundTint(.black)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    HStack(spacing: 20) {
                        Text(context.state.coolant < 0 ? "--°" : "\(context.state.coolant)°").foregroundColor(mLight)
                        Text(context.state.voltage.map { String(format: "%.1fV", $0) } ?? "--").foregroundColor(.green)
                    }
                }
            } compactLeading: {
                Text(context.state.coolant < 0 ? "--°" : "\(context.state.coolant)°").foregroundColor(mLight)
            } compactTrailing: {
                Text(context.state.voltage.map { String(format: "%.1fV", $0) } ?? "--").foregroundColor(.green)
            } minimal: {
                Circle().fill(context.state.connected ? Color.green : Color.red).frame(width: 10, height: 10)
            }
        }
    }
}

@main
struct TempMonBundle: WidgetBundle {
    var body: some Widget { TempMonLiveActivity() }
}
