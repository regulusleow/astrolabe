//
//  CGRect+Fields.swift
//  astrolabe
//
//  Created by regulusleow on 2026/12/14.
//

import Foundation

extension CGRect {
    /// Reads a finite, nonempty rectangle from hierarchy or screenshot metadata.
    init?(fields value: Any?) {
        guard let fields = value as? [String: Any],
              let x = (fields["x"] as? NSNumber)?.doubleValue,
              let y = (fields["y"] as? NSNumber)?.doubleValue,
              let width = (fields["width"] as? NSNumber)?.doubleValue,
              let height = (fields["height"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else {
            return nil
        }
        self.init(x: x, y: y, width: width, height: height)
    }
}
