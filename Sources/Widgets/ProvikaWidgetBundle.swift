//
//  ProvikaWidgetBundle.swift
//  ProvikaWidgets
//
//  Created by bbdyno on 4/19/26.
//

import SwiftUI
import WidgetKit

@main
struct ProvikaWidgetBundle: WidgetBundle {
    var body: some Widget {
        LaunchCameraControlWidget()
        LockedCameraControlWidget()
        RecordingActivityWidget()
    }
}
