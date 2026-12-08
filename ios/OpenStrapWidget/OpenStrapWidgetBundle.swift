//
//  OpenStrapWidgetBundle.swift
//  OpenStrapWidget
//
//  Created by Abdul Sahil - garden on 12/06/26.
//

import WidgetKit
import SwiftUI

@main
struct OpenStrapWidgetBundle: WidgetBundle {
    var body: some Widget {
        OpenStrapWidget()
        OpenStrapVitalsWidget()
        OpenStrapSleepWidget()
        OpenStrapOvernightWidget()
        OpenStrapBatteryWidget()
        OpenStrapWidgetLiveActivity()
        OpenStrapBreathingLiveActivity()
    }
}
