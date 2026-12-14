import ActivityKit
import SwiftUI
import WidgetKit

struct BuildCheckLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: BuildCheckActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 6) {
                Text("\(context.attributes.title) · \(status(context))").font(.headline)
                if !context.isStale {
                    Text("Return to Meatbox")
                }
            }
            .padding()
            .widgetURL(context.isStale ? nil : context.attributes.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text(context.attributes.title) }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.isStale ? "Expired" : context.state.progress)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if !context.isStale {
                        Text("Return to Meatbox")
                    }
                }
            } compactLeading: {
                Image(systemName: "checklist")
            } compactTrailing: {
                Text(context.isStale ? "Expired" : context.state.progress)
            } minimal: {
                Image(systemName: "checklist")
            }
            .widgetURL(context.isStale ? nil : context.attributes.url)
        }
    }

    private func status(_ context: ActivityViewContext<BuildCheckActivityAttributes>) -> String {
        context.isStale ? "Check expired" : "\(context.state.progress) checked"
    }
}
