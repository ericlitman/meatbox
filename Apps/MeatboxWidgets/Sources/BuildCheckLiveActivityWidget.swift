import ActivityKit
import SwiftUI
import WidgetKit

struct BuildCheckLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: BuildCheckActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 6) {
                Text("\(context.attributes.title) · \(context.state.progress) checked")
                    .font(.headline)
                Text("Return to Meatbox")
            }
            .padding()
            .widgetURL(context.attributes.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text(context.attributes.title) }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.progress) }
                DynamicIslandExpandedRegion(.bottom) { Text("Return to Meatbox") }
            } compactLeading: {
                Image(systemName: "checklist")
            } compactTrailing: {
                Text(context.state.progress)
            } minimal: {
                Image(systemName: "checklist")
            }
            .widgetURL(context.attributes.url)
        }
    }
}
