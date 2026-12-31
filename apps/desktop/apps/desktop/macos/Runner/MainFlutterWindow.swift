import Cocoa
import Darwin
import FlutterMacOS
import UniformTypeIdentifiers

class MainFlutterWindow: NSWindow {
  private var nearbyPair: NearbyPair?
  private var platformChannel: FlutterMethodChannel?
  private var backgroundChannel: FlutterMethodChannel?
  private var modelActivityChannel: FlutterMethodChannel?
  private var imageTextChannel: FlutterMethodChannel?
  private var imageTextJob: LocalImageText?
  private var imageTextCancelled = false
  private var selections: [String: (URL, Bool, String)] = [:]
  private let attachments = PersonalAttachmentPicker()
  private let sales = SalesPicker()
  private var pickerActive = false
  private var updateBusy = false
  private(set) lazy var exitMenu = DesktopExitMenu(window: self)
  private var modelActivities: [String: NSObjectProtocol] = [:]

  // The installation probe loads only the signed bridge from this app.
  // It runs before the Flutter engine, workspace store and user preferences.
  private func verifyInstallation() -> Never {
    guard let directory = Bundle.main.privateFrameworksURL,
          let identifier = Bundle.main.bundleIdentifier else { exit(2) }
    let bridge = directory.appendingPathComponent("orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge")
    guard let library = dlopen(bridge.path, RTLD_NOW | RTLD_LOCAL),
          let symbol = dlsym(library, "frb_get_rust_content_hash") else { exit(3) }
    typealias ContentHash = @convention(c) () -> Int32
    let contentHash = unsafeBitCast(symbol, to: ContentHash.self)()
    let receipt: [String: Any] = ["bundle_id": identifier, "bridge_content_hash": Int(contentHash)]
    guard var data = try? JSONSerialization.data(withJSONObject: receipt) else { exit(4) }
    data.append(10)
    FileHandle.standardOutput.write(data)
    dlclose(library)
    exit(0)
  }

  private func readText(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any], let id = args["id"] as? String,
          UUID(uuidString: id) != nil else {
      result(FlutterError(code: "OCR_IMAGE", message: nil, details: nil))
      return
    }
    if call.method == "cancel" {
      let matches = imageTextJob?.id == id
      if matches {
        imageTextCancelled = true
        imageTextJob?.cancel()
      }
      result(matches)
      return
    }
    guard call.method == "recognize" else { result(FlutterMethodNotImplemented); return }
    guard imageTextJob == nil else {
      result(FlutterError(code: "OCR_BUSY", message: nil, details: nil))
      return
    }
    guard args.count == 3, let hash = args["sha256"] as? String, hash.utf8.count == 64,
          let content = args["content"] as? FlutterStandardTypedData,
          content.type == .uInt8, content.data.count <= 655360 else {
      result(FlutterError(code: "OCR_IMAGE", message: nil, details: nil))
      return
    }
    let job = LocalImageText(id: id)
    imageTextJob = job
    imageTextCancelled = false
    let data = content.data
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let reply = Result { try job.recognize(data, expected: hash) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.imageTextJob === job else {
          result(FlutterError(code: "OCR_CANCELLED", message: nil, details: nil))
          return
        }
        self.imageTextJob = nil
        if self.imageTextCancelled {
          result(FlutterError(code: "OCR_CANCELLED", message: nil, details: nil))
          return
        }
        switch reply {
        case .success(let text):
          result(["id": id, "sha256": hash, "lines": text.lines, "regions": text.regions])
        case .failure(let error):
          let cause = (error as? LocalImageText.Failure) ?? .unavailable
          result(FlutterError(code: cause.rawValue, message: nil, details: nil))
        }
      }
    }
  }

  override func awakeFromNib() {
    if Array(CommandLine.arguments.dropFirst()) == ["--verify-installation"] {
      verifyInstallation()
    }
    if Array(CommandLine.arguments.dropFirst()) == ["--verify-update"] {
      guard let current = try? DesktopUpdate.running(),
            var data = try? JSONSerialization.data(withJSONObject: current.report) else { exit(6) }
      data.append(10)
      FileHandle.standardOutput.write(data)
      exit(0)
    }
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.title = "Orange Agent"
    self.contentMinSize = NSSize(width: 480, height: 470)
    if let screen = self.screen ?? NSScreen.main {
      let area = screen.visibleFrame
      let size = NSSize(width: min(1200, area.width * 0.92), height: min(780, area.height * 0.9))
      self.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                           width: size.width, height: size.height), display: true)
    }

    RegisterGeneratedPlugins(registry: flutterViewController)

    imageTextChannel = FlutterMethodChannel(
      name: "orange_agent/image_text", binaryMessenger: flutterViewController.engine.binaryMessenger)
    imageTextChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "OCR_CANCELLED", message: nil, details: nil))
        return
      }
      self.readText(call, result: result)
    }

    let background = FlutterMethodChannel(name: "orange_agent/background",
        binaryMessenger: flutterViewController.engine.binaryMessenger)
    backgroundChannel = background
    exitMenu.command = { [weak self] action, completion in
      guard let channel = self?.backgroundChannel else { completion(false); return }
      channel.invokeMethod(action, arguments: nil) { result in
        completion(result as? Bool ?? false)
      }
    }
    background.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(false); return }
      if call.method == "unavailable" { self.exitMenu.unavailable(); result(nil); return }
      guard call.method == "status", let args = call.arguments as? [String: Any],
            let active = args["active"] as? Int, let paused = args["paused"] as? Bool,
            let updates = args["updates"] as? Int, let issue = args["issue"] as? Bool,
            let model = args["model"] as? Bool else { result(FlutterMethodNotImplemented); return }
      self.exitMenu.statusChanged(active: active, paused: paused, updates: updates, issue: issue, model: model)
      result(nil)
    }

    modelActivityChannel = FlutterMethodChannel(name: "orange_agent/model_activity", binaryMessenger: flutterViewController.engine.binaryMessenger)
    modelActivityChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(FlutterError(code: "WINDOW_CLOSED", message: nil, details: nil)); return }
      if call.method == "beginModelActivity" {
        guard modelActivities.count < 32 else {
          result(FlutterError(code: "MODEL_ACTIVITY_LIMIT", message: nil, details: nil))
          return
        }
        let token = UUID().uuidString
        modelActivities[token] = ProcessInfo.processInfo.beginActivity(
          options: [.userInitiatedAllowingIdleSystemSleep], reason: "Run the user-selected local Orange Agent model")
        result(token)
        return
      }
      if call.method == "endModelActivity" {
        guard let args = call.arguments as? [String: Any], let token = args["token"] as? String else {
          result(FlutterError(code: "INVALID_MODEL_ACTIVITY", message: nil, details: nil))
          return
        }
        if let activity = modelActivities.removeValue(forKey: token) { ProcessInfo.processInfo.endActivity(activity) }
        result(nil)
        return
      }
      result(FlutterMethodNotImplemented)
    }

    platformChannel = FlutterMethodChannel(
      name: "orange_agent/platform",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    platformChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(FlutterError(code: "WINDOW_CLOSED", message: nil, details: nil)); return }
      if call.method == "personalExternalProviders" {
        ExternalProviders.handle(call, result)
        return
      }
      if ["discardSalesFiles","discardSalesDestination"].contains(call.method) {
        self.sales.perform(call,on:self,result:result)
        return
      }
      if ["selectSalesFiles","chooseSalesDestination","saveSalesBundle","verifySalesBundle"].contains(call.method) {
        guard !self.pickerActive, !self.updateBusy, self.attachedSheet == nil else {
          result(FlutterError(code:"PICKER_BUSY",message:nil,details:nil))
          return
        }
        self.pickerActive = true
        self.sales.perform(call, on: self) { [weak self] response in
          self?.pickerActive = false
          result(response)
        }
        return
      }
      if ["chooseDocumentCopies", "commitDocumentCopies", "discardDocumentCopies", "selectResearchFiles", "chooseResearchDestination", "chooseMissionDestination", "selectResearchDocument", "selectVisionSnapshot", "selectLocalMedia", "selectPersonalAttachment", "selectExtensionInput", "choosePersonalAttachmentDestination",
          "savePersonalAttachment", "discardPersonalAttachmentDestination"].contains(call.method) {
        guard !self.pickerActive, !self.updateBusy, self.attachedSheet == nil else {
          result(FlutterError(code: "PICKER_BUSY", message: nil, details: nil))
          return
        }
        self.pickerActive = true
        self.attachments.perform(call, on: self) { [weak self] response in
          self?.pickerActive = false
          result(response)
        }
        return
      }
      if ["desktopUpdateStatus", "checkDesktopUpdate", "inspectDesktopPackage", "downloadDesktopUpdate"].contains(call.method) {
        guard !self.pickerActive, !self.updateBusy, self.attachedSheet == nil else {
          result(FlutterError(code: "UPDATE_BUSY", message: nil, details: nil))
          return
        }
        self.updateBusy = true
        let finish: (DesktopUpdate.Report?) -> Void = { [weak self] report in
          DispatchQueue.main.async {
            self?.updateBusy = false
            result(report)
          }
        }
        if call.method == "desktopUpdateStatus" {
          DispatchQueue.global(qos: .userInitiated).async {
            do { finish(try DesktopUpdate.running().report) } catch { finish(DesktopUpdate.failure(error)) }
          }
        } else if call.method == "checkDesktopUpdate" {
          DispatchQueue.global(qos: .userInitiated).async { DesktopUpdate.check(completion: finish) }
        } else if call.method == "inspectDesktopPackage" {
          let panel = NSOpenPanel()
          panel.resolvesAliases = false
          panel.canChooseFiles = true
          panel.canChooseDirectories = false
          panel.allowsMultipleSelection = false
          panel.canCreateDirectories = false
          panel.treatsFilePackagesAsDirectories = false
          panel.prompt = "核验版本"
          panel.message = "选择已下载的开发归档或解压后的应用。只读核对，不安装或启动。"
          self.pickerActive = true
          panel.beginSheetModal(for: self) { response in
            self.pickerActive = false
            guard response == .OK, let url = panel.url else { finish(nil); return }
            DispatchQueue.global(qos: .userInitiated).async {
              let scoped = url.startAccessingSecurityScopedResource()
              defer { if scoped { url.stopAccessingSecurityScopedResource() } }
              do {
                let running = try DesktopUpdate.running()
                finish(try DesktopUpdate.inspect(url, policy: running.policy, system: running.system))
              } catch { finish(DesktopUpdate.failure(error)) }
            }
          }
        } else {
          guard let hash = call.arguments as? String, DesktopUpdate.matches(hash, "[a-f0-9]{64}") else {
            finish(["state": "invalidManifest"]); return
          }
          let panel = NSSavePanel()
          panel.nameFieldStringValue = "orange-desktop-" + String(hash.prefix(16)) + ".tar.gz"
          panel.message = "选择新的文件名。下载后核对签名与摘要，不覆盖已有文件或自动安装。"
          self.pickerActive = true
          panel.beginSheetModal(for: self) { response in
            self.pickerActive = false
            guard response == .OK, let url = panel.url else { finish(nil); return }
            DispatchQueue.global(qos: .utility).async {
              DesktopUpdate.check(confirmed: hash, destination: url, completion: finish)
            }
          }
        }
        return
      }
      if call.method == "browseNearbyNodes" {
        guard self.nearbyPair == nil else { result(FlutterError(code: "BUSY", message: nil, details: nil)); return }
        let discovery = NearbyPair()
        self.nearbyPair = discovery
        discovery.browse { [weak self] rows in
          self?.nearbyPair = nil
          if let rows = rows { result(rows) }
          else { result(FlutterError(code: "LAN_DISCOVERY", message: nil, details: nil)) }
        }
        return
      }
      if call.method == "chooseOwnedPair" {
        guard !self.pickerActive, !self.updateBusy, self.attachedSheet == nil else {
          result(FlutterError(code: "PICKER_BUSY", message: nil, details: nil))
          return
        }
        self.pickerActive = true
        let panel = NSOpenPanel()
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "在本机核对"
        panel.message = "请选择保存在本机、仅自己可读的 pair.json。此步不会连接设备。"
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else {
            self.pickerActive = false
            result(nil)
            return
          }
          DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            let offer = OwnedPairFile.read(url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            DispatchQueue.main.async {
              self.pickerActive = false
              if let offer, NSApp.isActive {
                result(offer)
              } else {
                result(FlutterError(code: "PAIR_FILE_UNAVAILABLE", message: nil, details: nil))
              }
            }
          }
        }
        return
      }
      if call.method == "inspectLocalWorker" || call.method == "inspectPersonalArchive" {
        let archive = call.method == "inspectPersonalArchive"
        guard !self.pickerActive, self.attachedSheet == nil else {
          result(FlutterError(code: "PICKER_BUSY", message: nil, details: nil))
          return
        }
        guard let input = call.arguments as? String,
              input.isEmpty || (!archive && WorkerInspection.parsePID(input) != nil) else {
          result(FlutterError(code: "INVALID_WORKER_PID", message: nil, details: nil))
          return
        }
        guard let pin = WorkerInspection.bundledPin() else {
          result(["state": "invalidPin"])
          return
        }
        let pid = WorkerInspection.parsePID(input)
        let panel = NSOpenPanel()
        panel.resolvesAliases = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = archive ? "核验服务包" : "核验程序"
        panel.message = archive
          ? "请选择 \(pin.archiveName)。只核对文件名和完整摘要，不解压或执行。"
          : "请选择个人服务包中的 bin/orange-worker。仅检查文件，不读取配置或启动进程。"
        self.pickerActive = true
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else {
            self.pickerActive = false
            result(nil)
            return
          }
          DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            let report = archive ? WorkerInspection.inspectArchive(url, pin: pin)
              : WorkerInspection.inspect(url, pin: pin, pid: pid)
            if scoped { url.stopAccessingSecurityScopedResource() }
            DispatchQueue.main.async {
              self.pickerActive = false
              result(report)
            }
          }
        }
        return
      }
      if call.method == "openPersonalTestCheckout" {
        guard let supplied = call.arguments as? String,
              let url = PersonalLoginURL.testCheckout(supplied) else {
          result(FlutterError(code: "CHECKOUT_DESTINATION_INVALID", message: nil, details: nil))
          return
        }
        result(NSWorkspace.shared.open(url))
        return
      }
      if call.method == "openPersonalJobLogin" {
        guard let supplied = call.arguments as? String,
              let marker = Bundle.main.url(forResource: "orange-model-embed", withExtension: "json"),
              let data = try? Data(contentsOf: marker),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let origin = manifest["personal_api_origin"] as? String,
              let url = PersonalLoginURL.checked(supplied, origin: origin) else {
          result(FlutterError(code: "JOB_LOGIN_URL_INVALID", message: nil, details: nil))
          return
        }
        result(NSWorkspace.shared.open(url))
        return
      }
      if call.method == "diagnosticVersions" {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        result([
          "desktop_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
          "os_version": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        ])
        return
      }
      if call.method == "savePersonalDiagnostics" {
        guard !self.pickerActive else {
          result(FlutterError(code: "PICKER_BUSY", message: nil, details: nil))
          return
        }
        guard let text = call.arguments as? String, let report = DiagnosticFile(text) else {
          result(FlutterError(code: "INVALID_REPORT", message: nil, details: nil))
          return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "orange-diagnostics.json"
        self.pickerActive = true
        panel.beginSheetModal(for: self) { [weak self] response in
          self?.pickerActive = false
          guard response == .OK, let url = panel.url else {
            result(false)
            return
          }
          do {
            try report.write(to: url)
            result(true)
          } catch {
            result(FlutterError(code: "DIAGNOSTICS_WRITE_FAILED", message: nil, details: nil))
          }
        }
        return
      }
      if call.method == "inspectProjectTools" || call.method == "openProjectTools" {
        let launch = call.method == "openProjectTools"
        guard call.arguments == nil, !self.updateBusy, !self.pickerActive, self.attachedSheet == nil else {
          result(FlutterError(code: "PICKER_BUSY", message: nil, details: nil))
          return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = launch ? "核对并打开" : "核对工具包"
        panel.message = launch
          ? "选择可信的 Orange-Project 工具文件夹。校验通过后将用系统打开 Orange-Project.command。不会传递项目路径、草稿或配对码。"
          : "选择应用映像中复制出的 Orange-Project 文件夹。只校验启动器、工具、离线依赖与默认代码模型，不执行程序，不保存目录权限。"
        self.pickerActive = true
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else {
            self.pickerActive = false
            result(nil)
            return
          }
          DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            let check = ProjectToolInspection.inspect(url)
            DispatchQueue.main.async {
              defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
                self.pickerActive = false
              }
              guard launch else { result(check.report); return }
              // Only the native picker can nominate a folder. Neither the
              // chat nor the Dart caller can supply a path or arguments.
              guard NSApp.isActive, self.isVisible, !self.updateBusy,
                    let command = ProjectToolInspection.launchURL(url, check: check) else {
                result(["state": "declined"])
                return
              }
              let opened = NSWorkspace.shared.open(command)
              result(["state": opened ? "opened" : "unavailable"])
            }
          }
        }
        return
      }
      if call.method == "modelServiceEnvironment" {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        result([
          "contentsDirectory": Bundle.main.bundleURL.appendingPathComponent("Contents", isDirectory: true).path,
          "ipcDirectory": FileManager.default.temporaryDirectory.appendingPathComponent("om", isDirectory: true).path,
          "osVersion": "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        ])
        return
      }
      if call.method == "chooseLocalTxt" {
        guard !self.pickerActive, let root = call.arguments as? String,
              self.selections.values.contains(where: { $0.2 == "workspace" && $0.0.path == root }) else {
          result(FlutterError(code: "TXT_WORKSPACE_REQUIRED", message: nil, details: nil))
          return
        }
        self.pickerActive = true
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowedContentTypes = [.plainText]
        panel.directoryURL = URL(fileURLWithPath: root, isDirectory: true)
        panel.prompt = "选择 TXT"
        panel.message = "请选择当前工作区内的 TXT。选择文件不会启动推理或上传。"
        panel.beginSheetModal(for: self) { response in
          self.pickerActive = false
          guard response == .OK, let file = panel.url else { result(nil); return }
          let path = file.standardizedFileURL.path
          guard path.hasPrefix(root + "/"), file.pathExtension.lowercased() == "txt" else {
            result(FlutterError(code: "TXT_INVALID_PATH", message: nil, details: nil))
            return
          }
          // Name only. Reads go through the original workspace grant in Rust.
          result(String(path.dropFirst(root.count + 1)))
        }
        return
      }
      if call.method == "chooseAgentService" {
        guard !self.pickerActive else { result(FlutterError(code:"PICKER_BUSY",message:nil,details:nil)); return }
        self.pickerActive = true
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "连接独立后台"
        panel.message = "选择运行中的 orange-agentd 个人资料文件夹。只连接本机套接字，关闭连接后释放本次目录权限。不会启动服务或导入文件。"
        panel.beginSheetModal(for:self) { response in
          self.pickerActive = false
          guard response == .OK, let url = panel.url else { result(nil); return }
          let path = url.resolvingSymlinksInPath().standardizedFileURL
          let scoped = path.startAccessingSecurityScopedResource()
          var metadata = stat()
          let endpoint = path.appendingPathComponent("agent.sock").path
          guard endpoint.utf8.count <= 100,
                lstat(endpoint,&metadata) == 0, metadata.st_mode & S_IFMT == S_IFSOCK,
                metadata.st_uid == geteuid(), metadata.st_mode & 0o077 == 0 else {
            if scoped { path.stopAccessingSecurityScopedResource() }
            result(FlutterError(code:"SERVICE_UNAVAILABLE",message:nil,details:nil))
            return
          }
          let selection = UUID().uuidString
          self.selections[selection] = (path,scoped,"agent_service")
          result(["selectionId":selection,"path":path.path])
        }
        return
      }
      if call.method == "releaseAgentService" {
        guard let args = call.arguments as? [String:Any], let id = args["selectionId"] as? String,
              let (path,scoped,purpose) = self.selections[id], purpose == "agent_service" else {
          result(FlutterError(code:"INVALID_SELECTION",message:nil,details:nil))
          return
        }
        self.selections.removeValue(forKey:id)
        if scoped { path.stopAccessingSecurityScopedResource() }
        result(nil)
        return
      }
      if call.method == "chooseWorkspace" || call.method == "chooseModelFile" || call.method == "chooseCreationWorkspace" || call.method == "chooseEditingWorkspace" || call.method == "chooseRecoveryInspectionWorkspace" || call.method == "chooseRecoveryWriteWorkspace" || call.method == "chooseRetentionWorkspace" || call.method == "chooseExportDestination" || call.method == "chooseExportInspectionDirectory" || call.method == "chooseExportRetirementDirectory" || call.method == "chooseExportRestorationDirectory" {
        guard !self.pickerActive else { result(FlutterError(code: "PICKER_BUSY", message: nil, details: nil)); return }
        self.pickerActive = true
        let panel = NSOpenPanel()
        let modelSelection = call.method == "chooseModelFile"
        let createSelection = call.method == "chooseCreationWorkspace"
        let editSelection = call.method == "chooseEditingWorkspace"
        let inspectionSelection = call.method == "chooseRecoveryInspectionWorkspace"
        let recoveryWriteSelection = call.method == "chooseRecoveryWriteWorkspace"
        let retentionSelection = call.method == "chooseRetentionWorkspace"
        let exportSelection = call.method == "chooseExportDestination"
        let exportRestoration = call.method == "chooseExportRestorationDirectory"
        let exportRetirement = call.method == "chooseExportRetirementDirectory"
        let exportInspection = call.method == "chooseExportInspectionDirectory"
        panel.canChooseDirectories = !modelSelection
        panel.canChooseFiles = modelSelection
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = modelSelection ? "导入模型" : (createSelection ? "允许提出新建请求" : "允许 Agent 读取")
        panel.message = modelSelection ? "请选择清单对应的 GGUF 文件。仅在大小与摘要校验通过后复制到应用缓存，不修改原文件。" : (createSelection ? "请选择与工作区相同的文件夹。Agent 只能在单独批准后创建新文件，不会覆盖现有文件。" : "请选择 Agent 可读取的工作区。本次仅开启 Agent 只读工具；文件创建和编辑需要另行授权，执行程序不在此权限内。")
        if editSelection {
          panel.prompt = "允许提出编辑请求"
          panel.message = "请选择与工作区相同的文件夹。每次修改现有文件都必须核对实际差异后单独批准；此授权不包含删除文件或执行程序。"
        }
        if inspectionSelection {
          panel.prompt = "允许恢复检查"
          panel.message = "请选择待核对运行的工作区。本次只读取文件状态；恢复写入需要另行授权并批准具体决定。"
        }
        if recoveryWriteSelection {
          panel.prompt = "允许处理待核对改动"
          panel.message = "请选择与检查目录相同的工作区。此权限仅用于已选改动的恢复处理；每个具体决定仍需核对实际状态后单独批准。"
        }
        if retentionSelection {
          panel.prompt = "管理保留原件"
          panel.message = "请选择对应运行的原工作区。查看保留版本后可单独确认原地归档；不会移动、删除文件或继续原任务。"
        }
        if exportSelection {
          panel.prompt = "选择导出目录"
          panel.message = "数据包将包含所选保留版本的实际内容。预览文件名、大小和摘要后仍需单独确认；不会覆盖已有文件或删除原件。"
        }
        if exportInspection {
          panel.prompt = "只读检查导出位置"
          panel.message = "请选择这条导出记录对应的目标目录。查看当前目标与暂存文件状态；不会恢复原目录权限。"
        }
        if exportRetirement {
          panel.prompt = "允许移入保留区"
          panel.message = "请选择当前检查的导出目录。核对具体文件后还需单独批准移出；文件保留在该目录的保留区，不会永久删除或释放空间。"
        }
        if exportRestoration {
          panel.prompt = "允许创建恢复副本"
          panel.message = "请选择当前检查的导出目录。核对保留项和新文件名后还需单独批准；只创建不覆盖的副本，保留区原件不删除。"
        }
        if modelSelection { panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data] }
        panel.beginSheetModal(for: self) { response in
          self.pickerActive = false
          guard response == .OK, let url = panel.url else { result(nil); return }
          let normalized = url.resolvingSymlinksInPath().standardizedFileURL
          let selection = UUID().uuidString
          let scoped = normalized.startAccessingSecurityScopedResource()
          let purpose = exportRestoration ? "export_restoration" : exportRetirement ? "export_retirement" : exportInspection ? "export_inspection" : exportSelection ? "export" : retentionSelection ? "retention" : modelSelection ? "model" : (createSelection ? "creation" : (editSelection ? "editing" : (inspectionSelection ? "recovery_inspection" : (recoveryWriteSelection ? "recovery_write" : "workspace"))))
          self.selections[selection] = (normalized, scoped, purpose)
          result(["selectionId": selection, "path": normalized.path])
        }
        return
      }
      if call.method == "releaseWorkspaceSelection" || call.method == "releaseModelSelection" || call.method == "releaseCreationSelection" || call.method == "releaseEditingSelection" || call.method == "releaseRecoveryInspectionSelection" || call.method == "releaseRecoveryWriteSelection" || call.method == "releaseRetentionSelection" || call.method == "releaseExportDestinationSelection" || call.method == "releaseExportInspectionSelection" || call.method == "releaseExportRetirementSelection" || call.method == "releaseExportRestorationSelection" {
        guard let arguments = call.arguments as? [String: Any], let id = arguments["selectionId"] as? String else {
          result(FlutterError(code: "INVALID_SELECTION", message: nil, details: nil)); return
        }
        let purpose = call.method == "releaseExportRestorationSelection" ? "export_restoration" : call.method == "releaseExportRetirementSelection" ? "export_retirement" : call.method == "releaseExportInspectionSelection" ? "export_inspection" : call.method == "releaseExportDestinationSelection" ? "export" : call.method == "releaseRetentionSelection" ? "retention" : call.method == "releaseModelSelection" ? "model" : (call.method == "releaseCreationSelection" ? "creation" : (call.method == "releaseEditingSelection" ? "editing" : (call.method == "releaseRecoveryInspectionSelection" ? "recovery_inspection" : (call.method == "releaseRecoveryWriteSelection" ? "recovery_write" : "workspace"))))
        if let (_, _, actual) = self.selections[id], actual != purpose {
          result(FlutterError(code: "SELECTION_PURPOSE_MISMATCH", message: nil, details: nil)); return
        }
        if let (url, scoped, _) = self.selections.removeValue(forKey: id), scoped { url.stopAccessingSecurityScopedResource() }
        result(nil)
        return
      }
      guard call.method == "applicationSupportDirectory" else { result(FlutterMethodNotImplemented); return }
      guard let directory = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask).first else {
        result(FlutterError(code: "DATA_DIRECTORY_UNAVAILABLE", message: nil, details: nil))
        return
      }
      result(directory.appendingPathComponent("OrangeAgent", isDirectory: true).path)
    }

    super.awakeFromNib()
    DispatchQueue.main.async { [weak self] in
      self?.exitMenu.install(in: NSApp.mainMenu)
    }
  }

  deinit {
    imageTextJob?.cancel()
    for activity in modelActivities.values { ProcessInfo.processInfo.endActivity(activity) }
    for (_, (url, scoped, _)) in selections where scoped { url.stopAccessingSecurityScopedResource() }
  }
}
