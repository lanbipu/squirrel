//
//  SquirrelConfig.swift
//  Squirrel
//
//  Created by Leo Liu on 5/9/24.
//

import AppKit

final class SquirrelConfig {
  private struct ColorCacheKey: Hashable {
    let option: String
    let colorSpace: SquirrelTheme.RimeColorSpace
  }

  private let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  private(set) var isOpen = false

  private var boolCache: [String: Bool?] = [:]
  private var doubleCache: [String: CGFloat?] = [:]
  private var stringCache: [String: String?] = [:]
  private var stringListCache: [String: [String]] = [:]
  private var colorCache: [ColorCacheKey: NSColor?] = [:]
  private var appOptionsCache: [String: [String: Bool]] = [:]
  private var config: RimeConfig = .init()
  private var baseConfig: SquirrelConfig?

  func openBaseConfig() -> Bool {
    close()
    isOpen = rimeAPI.config_open("squirrel", &config)
    return isOpen
  }

  func open(schemaID: String, baseConfig: SquirrelConfig?) -> Bool {
    close()
    isOpen = rimeAPI.schema_open(schemaID, &config)
    if isOpen {
      self.baseConfig = baseConfig
    }
    return isOpen
  }

  func close() {
    if isOpen {
      _ = rimeAPI.config_close(&config)
      baseConfig = nil
      isOpen = false
    }
    boolCache.removeAll()
    doubleCache.removeAll()
    stringCache.removeAll()
    stringListCache.removeAll()
    colorCache.removeAll()
    appOptionsCache.removeAll()
  }

  deinit {
    close()
  }

  func has(section: String) -> Bool {
    if isOpen {
      var iterator: RimeConfigIterator = .init()
      if rimeAPI.config_begin_map(&iterator, &config, section) {
        rimeAPI.config_end(&iterator)
        return true
      }
    }
    return false
  }

  func getBool(_ option: String) -> Bool? {
    guard isOpen else { return nil }
    if let cached = boolCache[option] {
      return cached
    }
    var value = false
    let result: Bool? = if rimeAPI.config_get_bool(&config, option, &value) {
      value
    } else {
      baseConfig?.getBool(option)
    }
    boolCache.updateValue(result, forKey: option)
    return result
  }

  func getDouble(_ option: String) -> CGFloat? {
    guard isOpen else { return nil }
    if let cached = doubleCache[option] {
      return cached
    }
    var value: Double = 0
    let result: CGFloat? = if rimeAPI.config_get_double(&config, option, &value) {
      CGFloat(value)
    } else {
      baseConfig?.getDouble(option)
    }
    doubleCache.updateValue(result, forKey: option)
    return result
  }

  func getString(_ option: String) -> String? {
    guard isOpen else { return nil }
    if let value = getLocalString(option) {
      return value
    }
    return baseConfig?.getString(option)
  }

  func getStringList(_ option: String) -> [String] {
    guard isOpen else { return [] }
    if let cached = stringListCache[option] {
      return cached
    }
    var iterator = RimeConfigIterator()
    let result: [String]
    if rimeAPI.config_begin_list(&iterator, &config, option) {
      var list = [String]()
      while rimeAPI.config_next(&iterator) {
        if let path = iterator.path, let cstr = rimeAPI.config_get_cstring(&config, path) {
          list.append(String(cString: cstr))
        }
      }
      rimeAPI.config_end(&iterator)
      result = list
    } else {
      result = baseConfig?.getStringList(option) ?? []
    }
    stringListCache[option] = result
    return result
  }

  func getColor(_ option: String, inSpace colorSpace: SquirrelTheme.RimeColorSpace) -> NSColor? {
    guard isOpen else { return nil }
    let cacheKey = ColorCacheKey(option: option, colorSpace: colorSpace)
    if let cached = colorCache[cacheKey] {
      return cached
    }
    let result: NSColor?
    if let colorStr = getLocalString(option) {
      // Do not fall through to baseConfig when this config defines the key with an invalid color value.
      result = color(from: colorStr, inSpace: colorSpace)
    } else {
      result = baseConfig?.getColor(option, inSpace: colorSpace)
    }
    colorCache.updateValue(result, forKey: cacheKey)
    return result
  }

  func getAppOptions(_ appName: String) -> [String: Bool] {
    guard isOpen else { return [:] }
    if let cached = appOptionsCache[appName] {
      return cached
    }
    let rootKey = "app_options/\(appName)"
    var appOptions = [String: Bool]()
    var iterator = RimeConfigIterator()
    if rimeAPI.config_begin_map(&iterator, &config, rootKey) {
      while rimeAPI.config_next(&iterator) {
        if let key = iterator.key, let path = iterator.path, let value = getBool(String(cString: path)) {
          appOptions[String(cString: key)] = value
        }
      }
      rimeAPI.config_end(&iterator)
    }
    appOptionsCache[appName] = appOptions
    return appOptions
  }
}

private extension SquirrelConfig {
  func getLocalString(_ option: String) -> String? {
    if let cached = stringCache[option] {
      return cached
    }
    let result = rimeAPI.config_get_cstring(&config, option).map { String(cString: $0) }
    stringCache.updateValue(result, forKey: option)
    return result
  }

  func color(from colorStr: String, inSpace colorSpace: SquirrelTheme.RimeColorSpace) -> NSColor? {
    if let matched = try? /0x([A-Fa-f0-9]{2})([A-Fa-f0-9]{2})([A-Fa-f0-9]{2})([A-Fa-f0-9]{2})/.wholeMatch(in: colorStr) {
      let (_, alpha, blue, green, red) = matched.output
      return color(alpha: Int(alpha, radix: 16)!, red: Int(red, radix: 16)!, green: Int(green, radix: 16)!, blue: Int(blue, radix: 16)!, colorSpace: colorSpace)
    } else if let matched = try? /0x([A-Fa-f0-9]{2})([A-Fa-f0-9]{2})([A-Fa-f0-9]{2})/.wholeMatch(in: colorStr) {
      let (_, blue, green, red) = matched.output
      return color(alpha: 255, red: Int(red, radix: 16)!, green: Int(green, radix: 16)!, blue: Int(blue, radix: 16)!, colorSpace: colorSpace)
    } else {
      return nil
    }
  }

  func color(alpha: Int, red: Int, green: Int, blue: Int, colorSpace: SquirrelTheme.RimeColorSpace) -> NSColor {
    switch colorSpace {
    case .displayP3:
      return NSColor(displayP3Red: CGFloat(red) / 255,
                     green: CGFloat(green) / 255,
                     blue: CGFloat(blue) / 255,
                     alpha: CGFloat(alpha) / 255)
    case .sRGB:
      return NSColor(srgbRed: CGFloat(red) / 255,
                     green: CGFloat(green) / 255,
                     blue: CGFloat(blue) / 255,
                     alpha: CGFloat(alpha) / 255)
    }
  }
}
