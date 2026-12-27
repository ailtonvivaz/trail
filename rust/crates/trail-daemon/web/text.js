// Every text a person reads, in the languages the apps speak. The apps' String Catalogs name the same things the same way.
const TEXT = {
  en: {
    search: 'Search Devices', available: 'Available', unavailable: 'Unavailable', none: 'No Devices', choose: 'Choose a Device', close: 'Close', more: 'More',
    home: 'Home', back: 'Back', recents: 'Recents', appSwitcher: 'App Switcher', rotateRight: 'Rotate Right', rotateLeft: 'Rotate Left', keyboard: 'Keyboard',
    lockRotation: 'Lock the device’s rotation', unlockRotation: 'Rotation locked on the device. Click to turn Auto-rotate on.', shake: 'Shake',
    using: '{} is using', takeOver: 'Take Over', takeOverHelp: 'Take over control of this device', stop: 'Stop', cancel: 'Cancel', retry: 'Try Again',
    connecting: 'Connecting…', starting: 'Starting…', stopping: 'Shutting Down…', restarting: 'Restarting…', opening: 'Opening…', releasing: 'Stopping…', takingOver: 'Taking Over…',
    reconnecting: 'Reconnecting…', reconnectingHelp: 'Check the cable or the Wi-Fi network. Trail reconnects on its own.',
    off: 'Device Off', start: 'Start', use: 'Use', stopUsing: 'Stop Using', shutDown: 'Shut Down', restart: 'Restart',
    viaUsb: 'Connected via USB', viaWifi: 'Connected via Wi-Fi', disconnected: 'Disconnected', attention: 'Couldn’t Open the Device',
    otherTrail: 'Another copy of Trail on this computer is using this device.', startFailed: 'Couldn’t Start the Device', stopFailed: 'Couldn’t Shut Down the Device',
    restartFailed: 'Couldn’t Restart the Device', openFailed: 'Couldn’t Open the Device', openFailedHelp: 'Try again, or stop using it.', actionFailed: 'Couldn’t Finish the Action',
    mirrorLost: 'Mirror Disconnected', noVideo: 'This browser can’t play the video of this device.', unreachable: 'Couldn’t reach Trail.',
    interrupts: 'An agent is using this device through Trail. Stopping interrupts what it’s doing.', readerTouch: 'Touch with VoiceOver requires iOS 27+',
    capture: 'Capture Screen', record: 'Record Screen', recording: 'Recording', stopRecording: 'Stop Recording', imageSaved: 'Image saved', videoSaved: 'Video saved', captureFailed: 'Couldn’t Save the Image',
    download: 'Download', downloadOptions: 'Download Options', deviceFrame: 'Device Frame', exporting: 'Exporting…', downloaded: 'Downloaded', downloadFailed: 'Couldn’t Download the Capture',
    volumeUp: 'Volume Up', volumeDown: 'Volume Down', power: 'Side Button', action: 'Action Button', cameraControl: 'Camera Control',
    closed: 'Closed', tent: 'Tent', laptop: 'Laptop', book: 'Book', open: 'Open',
  },
  'pt-BR': {
    search: 'Buscar Dispositivos', available: 'Disponíveis', unavailable: 'Indisponíveis', none: 'Nenhum Dispositivo', choose: 'Escolher Dispositivo', close: 'Fechar', more: 'Mais',
    home: 'Início', back: 'Voltar', recents: 'Recentes', appSwitcher: 'Seletor de Apps', rotateRight: 'Girar à Direita', rotateLeft: 'Girar à Esquerda', keyboard: 'Teclado',
    lockRotation: 'Bloquear a rotação do dispositivo', unlockRotation: 'Rotação bloqueada no dispositivo. Clique para ativar Girar automaticamente.', shake: 'Agitar',
    using: '{} está usando', takeOver: 'Assumir', takeOverHelp: 'Assumir o controle deste dispositivo', stop: 'Parar', cancel: 'Cancelar', retry: 'Tentar Novamente',
    connecting: 'Conectando…', starting: 'Ligando…', stopping: 'Desligando…', restarting: 'Reiniciando…', opening: 'Abrindo…', releasing: 'Parando…', takingOver: 'Assumindo…',
    reconnecting: 'Reconectando…', reconnectingHelp: 'Confira o cabo ou a rede Wi-Fi. O Trail reconecta sozinho.',
    off: 'Dispositivo Desligado', start: 'Ligar', use: 'Usar', stopUsing: 'Parar de Usar', shutDown: 'Desligar', restart: 'Reiniciar',
    viaUsb: 'Conectado por USB', viaWifi: 'Conectado por Wi-Fi', disconnected: 'Desconectado', attention: 'Não foi possível abrir o dispositivo',
    otherTrail: 'Outra cópia do Trail neste computador está usando este dispositivo.', startFailed: 'Não foi possível ligar o dispositivo', stopFailed: 'Não foi possível desligar o dispositivo',
    restartFailed: 'Não foi possível reiniciar o dispositivo', openFailed: 'Não foi possível abrir o dispositivo', openFailedHelp: 'Tente novamente ou pare de usá-lo.', actionFailed: 'Não foi possível concluir a ação',
    mirrorLost: 'Espelho Desconectado', noVideo: 'Este navegador não reproduz o vídeo deste dispositivo.', unreachable: 'Não foi possível acessar o Trail.',
    interrupts: 'Um agente está usando este dispositivo pelo Trail. Parar interrompe o que ele está fazendo.', readerTouch: 'Toque com VoiceOver requer iOS 27+',
    capture: 'Capturar Tela', record: 'Gravar Tela', recording: 'Gravando', stopRecording: 'Parar Gravação', imageSaved: 'Imagem salva', videoSaved: 'Vídeo salvo', captureFailed: 'Não foi possível salvar a imagem',
    download: 'Baixar', downloadOptions: 'Opções de Download', deviceFrame: 'Moldura do Dispositivo', exporting: 'Exportando…', downloaded: 'Baixado', downloadFailed: 'Não foi possível baixar a captura',
    volumeUp: 'Aumentar Volume', volumeDown: 'Diminuir Volume', power: 'Botão Lateral', action: 'Botão de Ação', cameraControl: 'Controle da Câmera',
    closed: 'Fechado', tent: 'Tenda', laptop: 'Notebook', book: 'Livro', open: 'Aberto',
  },
  'zh-Hans': {
    search: '搜索设备', available: '可用', unavailable: '不可用', none: '无设备', choose: '选取设备', close: '关闭', more: '更多',
    home: '主屏幕', back: '返回', recents: '最近使用', appSwitcher: 'App切换器', rotateRight: '向右旋转', rotateLeft: '向左旋转', keyboard: '键盘',
    lockRotation: '锁定设备的旋转', unlockRotation: '设备上的旋转已锁定。点按以打开“自动旋转”。', shake: '摇晃',
    using: '{}正在使用', takeOver: '接管', takeOverHelp: '接管此设备的控制权', stop: '停止', cancel: '取消', retry: '重试',
    connecting: '正在连接…', starting: '正在开机…', stopping: '正在关机…', restarting: '正在重启…', opening: '正在打开…', releasing: '正在停止…', takingOver: '正在接管…',
    reconnecting: '正在重新连接…', reconnectingHelp: '请检查线缆或Wi-Fi网络。Trail会自动重新连接。',
    off: '设备已关机', start: '开机', use: '使用', stopUsing: '停止使用', shutDown: '关机', restart: '重启',
    viaUsb: '已通过USB连接', viaWifi: '已通过Wi-Fi连接', disconnected: '已断开连接', attention: '无法打开设备',
    otherTrail: '这台电脑上的另一个Trail正在使用此设备。', startFailed: '无法启动设备', stopFailed: '无法关闭设备',
    restartFailed: '无法重启设备', openFailed: '无法打开设备', openFailedHelp: '请重试，或停止使用它。', actionFailed: '无法完成操作',
    mirrorLost: '镜像画面已断开连接', noVideo: '此浏览器无法播放此设备的视频。', unreachable: '无法连接Trail。',
    interrupts: '有智能体正在通过Trail使用此设备。停止会中断它正在进行的操作。', readerTouch: '旁白触控手势需要 iOS 27 或更高版本',
    capture: '截屏', record: '录屏', recording: '正在录制', stopRecording: '停止录制', imageSaved: '图像已存储', videoSaved: '视频已存储', captureFailed: '无法保存图像',
    download: '下载', downloadOptions: '下载选项', deviceFrame: '设备边框', exporting: '正在导出…', downloaded: '已下载', downloadFailed: '无法下载截屏或录屏',
    volumeUp: '调高音量', volumeDown: '调低音量', power: '侧边按钮', action: '操作按钮', cameraControl: '相机控制',
    closed: '合上', tent: '帐篷', laptop: '笔记本电脑', book: '书本', open: '展开',
  },
}

const language = navigator.languages.map(tag => /^pt/i.test(tag) ? 'pt-BR' : /^zh/i.test(tag) ? 'zh-Hans' : /^en/i.test(tag) ? 'en' : '').find(Boolean) ?? 'en'
document.documentElement.lang = language

export const text = TEXT[language]
export const fill = (sentence, value) => sentence.replace('{}', () => value)
/** Text from outside the page (a device's name, an agent's) before it goes into markup. */
export const escaped = value => String(value).replace(/[&<>"']/g, mark => `&#${mark.charCodeAt()};`)
