import QtQuick
import QtQuick.Effects
import Quickshell
import Quickshell.Io
import Quickshell.Services.Polkit
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "PolkitModel.js" as PolkitModel
import "../lightqv.cyberpunk-lock" as LockArt
import "../lightqv.cyberpunk-lock/AuthLayout.js" as AuthLayout

Item {
  id: root

  property string fontFamily: "JetBrainsMono Nerd Font"
  property color accent: Commons.Color.polkit.accent
  property color background: Commons.Color.polkit.background
  property color foreground: Commons.Color.polkit.text
  property color border: Commons.Color.polkit.border
  property color borderError: Commons.Color.polkit.borderError
  property color scrim: Commons.Color.polkit.scrim
  // Set immediately on polkit auth success or cancel so the overlay drops its
  // exclusive keyboard focus and pointer grab without waiting for polkitd to
  // finish tearing down the D-Bus flow.
  property bool dismissed: false
  property bool submitted: false
  property bool cancelRevealed: false
  property string currentMessage: ""
  // What a command asked its next prompt to say (omarchy.polkit expect): one
  // prompt, for that program, within a minute. Kept as currentLabel.
  property var expected: null
  property string currentLabel: ""
  // The coding agent a pkexec prompt comes from ({ mark, name, light }). Its
  // name joins the heading; the heading waits up to a second for the answer.
  property var currentAgent: null
  property bool requesterPending: false
  property int requestSerial: 0
  property string currentPrompt: ""
  property string currentSupplementary: ""
  property bool responseRequired: false
  property bool responseVisible: false
  property bool failed: false
  property bool errorFlash: false
  property bool fingerprintConfigured: false
  property bool laptopClosed: false
  property int shakeOffset: 0
  property bool capturePending: false
  property bool captureReady: false
  property int captureVersion: 0
  readonly property string capturePath: Quickshell.env("XDG_RUNTIME_DIR") + "/lightqv-cyberpunk-polkit.png"
  readonly property string wallpaperPath: "file://" + Quickshell.env("HOME") + "/.local/state/omarchy/current/background"
  // The encrypted drive being asked for (omarchy-drive-unlock), not polkit:
  // the card unlocks it with the password itself, so a wrong one is asked again.
  property string driveDevice: ""
  property string driveLabel: ""
  // Drives waiting their turn, as { device, label }: one card at a time.
  property var driveQueue: []
  readonly property bool dialogVisible: (polkitAgent.isActive && !dismissed) || driveDevice !== ""

  onSubmittedChanged: if (submitted) hideCancel()

  PointerMoveGate {
    id: pointerGate
    threshold: 8
  }

  function hideCancel() {
    cancelRevealed = false
    pointerGate.reset()
  }
  // Fingerprint owns the view until PAM requests a password, including when
  // the clamshell gate bypasses the inaccessible sensor.
  readonly property bool fingerprintMode: fingerprintConfigured && !laptopClosed && dialogVisible && !responseRequired && !submitted && !errorFlash

  function authorizationLabel(message) {
    var label = PolkitModel.singleLine(currentLabel)
    if (label !== "") return label
    var text = message ? PolkitModel.authorizationLabel(message, I18n.t, currentAgent ? currentAgent.name : "") : ""
    return text !== "" ? text : I18n.t("polkit.authenticationNeeded")
  }
  // The command a pkexec prompt runs, shown on a dimmer second line.
  readonly property string labelProgram: PolkitModel.singleLine(PolkitModel.promptProgram(currentMessage))

  // The stock agent's IPC target: omarchy-drive-unlock and fingerprint setup
  // call it whichever Polkit provider is enabled.
  ShellIpc {
    target: "omarchy.polkit"
    function expect(program: string, label: string): string {
      root.expected = { program: program, label: label, until: Date.now() + 60000 }
      return "ok"
    }
    function unlockDrive(device: string, label: string): string {
      root.queueDrive(device, label)
      return "ok"
    }
  }

  function loadPamConfig(raw) { fingerprintConfigured = PolkitModel.fingerprintConfiguredFromPamConfig(raw) }
  function refreshLidState() { if (!laptopClosedProc.running) laptopClosedProc.running = true }

  function resetSnapshot() {
    capturePending = false
    captureReady = false
    if (!clearCaptureProc.running) clearCaptureProc.running = true
    currentMessage = ""
    currentLabel = ""
    clearRequester()
    currentPrompt = ""
    currentSupplementary = ""
    responseRequired = false
    responseVisible = false
    failed = false
    errorFlash = false
    submitted = false
    hideCancel()
    passwordInput.text = ""
  }

  function clearRequester() {
    currentAgent = null
    requesterPending = false
    requesterTimeout.stop()
    // A lookup still running is for a prompt that's gone.
    requestSerial++
  }

  function syncFromFlow() {
    var flow = polkitAgent.flow
    if (!flow) return
    currentMessage = String(flow.message || "")
    currentPrompt = String(flow.inputPrompt || "")
    currentSupplementary = String(flow.supplementaryMessage || "")
    responseRequired = !!flow.isResponseRequired
    responseVisible = !!flow.responseVisible
    failed = !!flow.failed
    if (responseRequired) submitted = false
  }

  function startCapture() {
    captureReady = false
    capturePending = true
    captureWait.restart()
    if (!captureProc.running) captureProc.running = true
  }

  function queueDrive(device, label) {
    if (device === driveDevice || driveQueue.some(function(d) { return d.device === device })) return
    driveQueue = driveQueue.concat([{ device: device, label: label }])
    nextDrive()
  }

  function nextDrive() {
    if (driveDevice !== "" || (polkitAgent.isActive && !dismissed) || driveQueue.length === 0) return
    var next = driveQueue[0]
    driveQueue = driveQueue.slice(1)
    beginDrive(next.device, next.label)
  }

  function beginDrive(device, label) {
    resetSnapshot()
    driveDevice = device
    driveLabel = label
    currentLabel = I18n.t("polkit.unlockDrive").replace("%1", label)
    responseRequired = true
    startCapture()
    scanAnimation.restart()
    Qt.callLater(refocus)
  }

  function driveChecked(device, exitCode, error) {
    if (exitCode === 0) driveQueue = driveQueue.filter(function(d) { return d.device !== device })
    // An answer for a drive no longer asked for (cancelled, or set aside for polkit).
    if (device !== driveDevice) return
    if (exitCode !== 0 && /Incorrect passphrase|No passphrase/.test(error)) {
      triggerFailureFeedback()
      return
    }
    if (exitCode !== 0) console.warn("omarchy drive unlock failed: " + error.trim())
    driveDevice = ""
    resetSnapshot()
    nextDrive()
  }

  function beginFlow() {
    // Polkit's own request takes the card; a drive being asked for waits first in line.
    if (driveDevice !== "") {
      driveQueue = [{ device: driveDevice, label: driveLabel }].concat(driveQueue)
      driveDevice = ""
    }
    // A new request starts fresh even if the previous flow is still tearing down.
    dismissed = false
    startCapture()
    submitted = false
    hideCancel()
    passwordInput.text = ""
    refreshLidState()
    syncFromFlow()
    // Taken here, not in syncFromFlow: Quickshell sets the flow (and isActive)
    // before it says the request started.
    currentLabel = PolkitModel.expectedLabel(currentMessage, expected, Date.now())
    if (currentLabel !== "") expected = null
    findRequester()
    scanAnimation.restart()
    Qt.callLater(refocus)
  }

  // Only a pkexec prompt names the command line its process can be found by.
  // A lookup that hangs gives the heading back after a second.
  function findRequester() {
    clearRequester()
    requesterPending = PolkitModel.promptProgram(currentMessage) !== ""
    if (!requesterPending) return
    requesterTimeout.restart()
    lookUpRequester()
  }

  function lookUpRequester() {
    if (requesterProc.running) return
    requesterProc.forSerial = requestSerial
    requesterProc.command = ["python3", Quickshell.env("OMARCHY_PATH") + "/shell/plugins/polkit/requester.py", PolkitModel.promptProgram(currentMessage)]
    requesterProc.running = true
  }

  function dismissPolkit() {
    dismissed = true
    // A queued drive may already have taken the card if cancelRequest() ran first.
    if (driveDevice === "") {
      resetSnapshot()
      nextDrive()
    }
  }

  function refocus() {
    if (!dialogVisible || capturePending) return
    if (fingerprintMode) keyCatcher.forceActiveFocus()
    else passwordInput.forceActiveFocus()
  }

  function submitResponse() {
    if (driveDevice !== "") {
      if (submitted) return
      submitted = true
      errorFlash = false
      driveUnlock.secret = passwordInput.text
      driveUnlock.device = driveDevice
      driveUnlock.command = ["udisksctl", "unlock", "--no-user-interaction", "--block-device", driveDevice, "--key-file", "/dev/stdin"]
      driveUnlock.stdinEnabled = true
      driveUnlock.running = true
      passwordInput.text = ""
      keyCatcher.forceActiveFocus()
      return
    }
    var flow = polkitAgent.flow
    if (!flow || !flow.isResponseRequired) return
    submitted = true
    errorFlash = false
    flow.submit(passwordInput.text)
    passwordInput.text = ""
    keyCatcher.forceActiveFocus()
  }

  function cancelRequest() {
    var flow = polkitAgent.flow
    var hadDrive = driveDevice !== ""
    driveDevice = ""
    if (!hadDrive && polkitAgent.isActive) dismissed = true
    resetSnapshot()
    if (!hadDrive && flow) flow.cancelAuthenticationRequest()
    nextDrive()
  }

  function triggerFailureFeedback() {
    submitted = false
    errorFlash = true
    passwordInput.text = ""
    errorTimer.restart()
    shakeAnimation.restart()
    scanAnimation.restart()
    Qt.callLater(refocus)
  }

  Timer {
    id: errorTimer
    interval: 1200
    onTriggered: root.errorFlash = false
  }
  Timer {
    id: captureWait
    interval: 850
    onTriggered: { root.capturePending = false; root.refocus() }
  }
  Process {
    id: captureProc
    command: [Quickshell.env("HOME") + "/.config/omarchy/plugins/lightqv.cyberpunk-polkit/capture-auth", root.capturePath]
    onExited: function(code) {
      root.captureReady = code === 0 && root.dialogVisible
      root.captureVersion += 1
      root.capturePending = false
      captureWait.stop()
      root.refocus()
    }
  }
  Process {
    id: clearCaptureProc
    command: ["rm", "-f", "--", root.capturePath]
  }
  LockArt.SignalRhythm {
    id: rhythm
    repeatWhileVisible: root.dialogVisible && !root.capturePending
    reducedMotion: Quickshell.env("OMARCHY_REDUCED_MOTION") === "1"
  }
  SequentialAnimation {
    id: shakeAnimation
    NumberAnimation { target: root; property: "shakeOffset"; to: -8; duration: 35; easing.type: Easing.OutQuad }
    NumberAnimation { target: root; property: "shakeOffset"; to: 8; duration: 50; easing.type: Easing.InOutQuad }
    NumberAnimation { target: root; property: "shakeOffset"; to: 0; duration: 55; easing.type: Easing.OutQuad }
  }
  SequentialAnimation {
    id: scanAnimation
    NumberAnimation { target: scanLine; property: "opacity"; from: 0; to: 0.75; duration: 65 }
    NumberAnimation { target: scanLine; property: "y"; from: inputField.y - 10; to: inputField.y + inputField.height + 10; duration: 230 }
    NumberAnimation { target: scanLine; property: "opacity"; to: 0; duration: 90 }
  }
  FileView {
    path: "/etc/pam.d/polkit-1"
    watchChanges: true
    printErrors: false
    onLoaded: root.loadPamConfig(text())
    onLoadFailed: root.fingerprintConfigured = false
    onFileChanged: reload()
  }
  Process {
    id: requesterProc
    property int forSerial: 0
    stdout: StdioCollector { id: requesterOut; waitForEnd: true }
    onExited: {
      if (forSerial === root.requestSerial) {
        requesterTimeout.stop()
        if (root.dialogVisible) root.currentAgent = PolkitModel.parseRequester(requesterOut.text)
        root.requesterPending = false
      } else if (root.requesterPending) {
        Qt.callLater(root.lookUpRequester)
      }
    }
  }
  Timer {
    id: requesterTimeout
    interval: 1000
    onTriggered: {
      root.requestSerial++
      root.requesterPending = false
    }
  }
  // The password goes over stdin, never argv, and closing stdin ends it.
  Process {
    id: driveUnlock
    property string secret: ""
    property string device: ""
    stderr: StdioCollector { id: driveUnlockError; waitForEnd: true }
    onStarted: {
      write(secret)
      secret = ""
      stdinEnabled = false
    }
    onExited: function(exitCode) { root.driveChecked(device, exitCode, String(driveUnlockError.text || "")) }
  }
  Process {
    id: laptopClosedProc
    command: ["bash", "-c", "omarchy-hw-laptop-closed && echo closed || echo open"]
    stdout: StdioCollector { id: laptopClosedOut; waitForEnd: true }
    onExited: root.laptopClosed = String(laptopClosedOut.text || "").trim() === "closed"
  }

  PolkitAgent {
    id: polkitAgent
    path: "/org/omarchy/PolkitAgent"
    onAuthenticationRequestStarted: root.beginFlow()
    onIsActiveChanged: {
      if (isActive) root.syncFromFlow()
      else {
        root.dismissed = false
        if (root.driveDevice === "") {
          root.resetSnapshot()
          root.nextDrive()
        }
      }
    }
    onIsRegisteredChanged: {
      if (isRegistered) console.log("omarchy polkit agent registered")
      else console.warn("omarchy polkit agent is not registered; another agent may be running")
    }
  }
  Connections {
    target: polkitAgent.flow
    function onIsResponseRequiredChanged() {
      root.syncFromFlow()
      if (!polkitAgent.flow || !polkitAgent.flow.isResponseRequired) passwordInput.text = ""
      Qt.callLater(root.refocus)
    }
    function onInputPromptChanged() { root.syncFromFlow() }
    function onResponseVisibleChanged() { root.syncFromFlow() }
    function onSupplementaryMessageChanged() { root.syncFromFlow() }
    function onFailedChanged() { root.syncFromFlow() }
    function onAuthenticationFailed() { root.syncFromFlow(); root.triggerFailureFeedback() }
    function onAuthenticationSucceeded() { root.dismissPolkit() }
    function onAuthenticationRequestCancelled() { root.dismissPolkit() }
  }

  PanelWindow {
    id: panel
    Binding { target: panel.contentItem; property: "LayoutMirroring.enabled"; value: Commons.I18n.rightToLeft }
    Binding { target: panel.contentItem; property: "LayoutMirroring.childrenInherit"; value: true }
    visible: root.dialogVisible && !root.capturePending
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "omarchy-polkit"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
    exclusionMode: ExclusionMode.Ignore

    Image {
      id: backdrop
      anchors.fill: parent
      source: root.captureReady ? "file://" + root.capturePath + "?v=" + root.captureVersion : root.wallpaperPath
      fillMode: Image.PreserveAspectCrop
      asynchronous: true
      cache: false
    }
    MultiEffect {
      anchors.fill: backdrop
      source: backdrop
      autoPaddingEnabled: false
      blurEnabled: backdrop.status === Image.Ready
      blur: 0.22
      blurMax: 48
      blurMultiplier: 1.0
      contrast: -0.02
    }
    Rectangle { anchors.fill: parent; color: root.scrim }
    LockArt.SignalFault {
      anchors.fill: parent
      imageSource: backdrop.source
      phase: rhythm.phase
      strength: rhythm.intensity
      variant: rhythm.variant
      red: root.accent
      cyan: root.border
    }
    // Pointer movement (or a click) reveals a mouse route to abort.
    HoverHandler {
      onPointChanged: {
        if (hovered && !root.cancelRevealed && pointerGate.moved(panel.contentItem, point.position))
          root.cancelRevealed = true
      }
    }
    MouseArea {
      anchors.fill: parent
      onClicked: {
        root.cancelRevealed = true
        root.refocus()
      }
    }

    LockArt.LockHud {
      id: hud
      anchors.fill: parent
      fieldWidth: Math.min(381, panel.width * 0.8)
      fieldHeight: 54
      fieldYOffset: Math.min(112, panel.height * 0.105)
      red: root.accent
      cyan: root.border
      textColor: root.foreground
      mutedColor: Util.alpha(root.foreground, 0.55)
      fontFamily: root.fontFamily
      userLabel: Quickshell.env("USER") || "LOCAL USER"
      topLeftLabel: "//  LOCAL  /  PRIVILEGED ACCESS"
      topRightLabel: "AUTHORIZATION REQUIRED"
      showClock: false
      submitLabel: "SUBMIT"
      hintLabel: "ESC ABORT  /  ENTER CONFIRM"
      fingerprintMode: root.fingerprintMode
      fingerprintAvailable: root.fingerprintConfigured
      authenticating: root.submitted
      failed: root.errorFlash
      signalPulse: rhythm.intensity
      onLoginRequested: if (root.responseRequired && !root.submitted && !root.fingerprintMode) root.submitResponse()
    }
    Column {
      x: (parent.width - hud.fieldWidth) / 2
      y: hud.fieldCenter - hud.fieldHeight / 2 - 128
      width: hud.fieldWidth
      spacing: 2
      // Wait for the requester lookup when the heading would name it.
      visible: !root.requesterPending || PolkitModel.singleLine(root.currentLabel) !== ""
      Text {
        width: parent.width
        text: root.authorizationLabel(root.currentMessage)
        textFormat: Text.PlainText
        maximumLineCount: 1
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: 11
        elide: Text.ElideRight
        opacity: 0.8
      }
      Text {
        width: parent.width
        visible: text !== ""
        text: root.labelProgram
        textFormat: Text.PlainText
        maximumLineCount: 1
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: 10
        elide: Text.ElideMiddle
        opacity: 0.5
      }
    }
    Text {
      id: abortControl
      readonly property real shown: root.cancelRevealed ? 1 : 0
      anchors.horizontalCenter: parent.horizontalCenter
      y: hud.fieldCenter - hud.fieldHeight / 2 - AuthLayout.fieldY + AuthLayout.promptHeight + 10
      visible: shown > 0
      opacity: abortArea.containsMouse ? 1 : 0.72
      text: "[ ABORT ]"
      textFormat: Text.PlainText
      color: abortArea.containsMouse ? root.accent : root.foreground
      font.family: root.fontFamily
      font.pixelSize: 12
      font.letterSpacing: 2
      MouseArea {
        id: abortArea
        anchors.fill: parent
        anchors.margins: -6
        enabled: root.cancelRevealed
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: root.cancelRequest()
      }
    }
    Item {
      id: keyCatcher
      anchors.fill: parent
      focus: true
      Keys.priority: Keys.BeforeItem
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) {
          root.cancelRequest()
          event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          if (root.responseRequired && !root.fingerprintMode) root.submitResponse()
          event.accepted = true
        }
      }
    }
    OpticalGlyph {
      anchors.horizontalCenter: parent.horizontalCenter
      y: hud.fieldCenter - height / 2
      width: Math.round(hud.fieldHeight * 0.8)
      height: width
      visible: root.fingerprintMode
      text: "󰈷"
      fontFamily: root.fontFamily
      fontSize: Math.round(hud.fieldHeight * 0.8)
      color: root.errorFlash ? Commons.Color.polkit.textError : root.accent
    }
    Rectangle {
      id: inputField
      width: hud.fieldWidth
      height: hud.fieldHeight
      anchors.centerIn: parent
      anchors.verticalCenterOffset: hud.fieldYOffset
      anchors.horizontalCenterOffset: root.shakeOffset
      visible: !root.fingerprintMode
      color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 22 / 255)
      border.color: root.errorFlash ? root.borderError : root.accent
      border.width: 1
      clip: true
      Rectangle { width: 4; height: parent.height; color: root.accent }
      Text {
        x: 24
        anchors.verticalCenter: parent.verticalCenter
        text: ">"
        color: root.accent
        font.family: root.fontFamily
        font.pixelSize: 19
      }
      TextInput {
        id: passwordInput
        anchors.fill: parent
        anchors.leftMargin: 56
        anchors.rightMargin: 20
        verticalAlignment: TextInput.AlignVCenter
        activeFocusOnPress: true
        clip: true
        echoMode: root.responseVisible ? TextInput.Normal : TextInput.Password
        passwordMaskDelay: 0
        color: root.responseVisible ? root.foreground : "transparent"
        selectionColor: root.responseVisible ? Util.alpha(root.border, 0.45) : "transparent"
        selectedTextColor: root.responseVisible ? root.foreground : "transparent"
        font.family: root.fontFamily
        font.pixelSize: 18
        // Qt can change cursorVisible when focus changes. An empty delegate
        // guarantees that masked mode cannot paint a second native caret.
        cursorDelegate: Item {}
        readOnly: root.submitted || root.errorFlash
        enabled: root.dialogVisible
        onAccepted: root.submitResponse()
        onTextEdited: root.hideCancel()
        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape) { root.cancelRequest(); event.accepted = true }
        }
      }
      Text {
        anchors.left: parent.left
        anchors.leftMargin: 56
        anchors.right: parent.right
        anchors.rightMargin: 56
        horizontalAlignment: Text.AlignHCenter
        anchors.verticalCenter: parent.verticalCenter
        text: root.errorFlash ? "ACCESS DENIED" : (root.submitted ? "VERIFYING..." : "ENTER PASSWORD")
        visible: passwordInput.text.length === 0
        color: root.errorFlash ? root.borderError : root.foreground
        opacity: root.errorFlash ? 1 : 0.50
        font.family: root.fontFamily
        font.pixelSize: 18
      }
      LockArt.PasswordSlots {
        anchors.fill: parent
        input: passwordInput
        accent: root.accent
        selectionColor: Util.alpha(root.border, 0.45)
        caretEnabled: !root.submitted && !root.errorFlash
        visible: !root.responseVisible
      }
      Rectangle {
        x: passwordInput.x + passwordInput.cursorRectangle.x
        y: passwordInput.y + passwordInput.cursorRectangle.y
        width: 2; height: passwordInput.cursorRectangle.height
        color: root.accent
        visible: root.responseVisible && passwordInput.activeFocus && !root.submitted && !root.errorFlash
      }
    }
    Rectangle {
      id: scanLine
      x: inputField.x
      width: inputField.width
      height: 2
      color: root.accent
      opacity: 0
      z: 4
    }
  }
}
