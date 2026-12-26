# Oil Find 架构

## 目标

| 维度 | 要求 |
| --- | --- |
| 覆盖 | 默认索引启动卷上的个人文件与应用；依赖目录、包内部、`~/Library`、系统目录可在设置里打开，全开即整盘；免费应用自动索引当前连接的本地外置卷；离线目录由可选扩展提供来源 |
| 速度 | 单来源：3 个字符以上的查询在 1000 万条目上 p95 ≤ 30 ms，单字符 ≤ 80 ms；多来源：85 万 + 两份各 100 万条目时，3 字符以上 p95 ≤ 15 ms，单字符 ≤ 80 ms（验收目标） |
| 实时 | 在线来源的文件新增、删除、改名、移动在 1 秒内反映到索引；卷退出前取消扫描与监听，免费来源撤下并保留目录文件，可选扩展可提供离线来源 |
| 启动 | 启动盘已有索引加载 ≤ 1.5 秒，随后用 FSEvents 历史补齐变动；其他来源在后台载入，不阻塞搜索面板 |
| 内存 | 平均每条目 ≤ 70 字节（含哈希表） |
| 交互 | ⇧⌘F 唤起，面板在屏幕正中，键盘即可完成全部操作 |

免费核心提供文件名与路径搜索。可选私有扩展的产品能力由其独立仓库定义。

### 不做的事

不索引网络卷，不做沙盒化上架或图片内容识别。外置卷发现、逐盘设置与推出监听由公开应用库负责，核心不依赖 AppKit；磁盘映像只在调试和测试中作为卷索引验证对象。

## 工程结构

```
oil-find/
  Package.swift
  Sources/
    COilFind/                 C：SIMD 子串扫描、目录批量读取、名称比较
      include/coilfind.h
      coilfind.c
    OilFindCore/              Swift：索引与搜索引擎，不依赖 AppKit
      Classifier.swift     条目分类：kind、包、噪声、隐藏
      IndexStore.swift     SoA 存储、读 API、路径还原
      IndexStore+Build.swift      由扫描结果构建
      IndexStore+Mutation.swift   哈希表、增删改、清扫、压实
      IndexStore+Persistence.swift
      Scanner.swift        并行目录遍历
      Pinyin.swift         汉字转拼音、备用搜索键
      Query.swift          查询语法解析
      Searcher.swift       搜索执行、打分、排序
      FSWatcher.swift      FSEvents 封装
      VolumeIdentity.swift 卷身份：卷 UUID，缺失时用分区 UUID
      IndexManager.swift   加载、扫描、监听、保存的编排
      IndexConfig.swift    根路径、排除规则、指纹
      Coverage.swift       未覆盖统计与单路径检查
      SearchCache.swift    增量收窄与结果缓存
      Update/              版本检查、下载、校验与安装
    OilFindApp/               应用库：AppKit、语言管理、SwiftUI 设置与中性扩展点
      ExternalVolumes.swift       本地外置卷发现与 Disk Arbitration 推出监听
      ExternalDriveCatalog.swift  在线索引、逐盘设置、目录持久化与只读通知
      ExternalDriveSettings.swift 外置磁盘免费设置
    OilFind/main.swift        可执行应用的组装入口
    oilfind-cli/              命令行工具，用于验证引擎
  Tests/OilFindCoreTests/
  Tests/OilFindUITests/
  Tests/Scripts/
  site/                       Next.js 官网与更新静态资源
  Resources/Info.plist
  Resources/AppIcon.icns
  scripts/build-app.sh
  docs/
```

`Package.swift`：`swift-tools-version:5.10`，`platforms: [.macOS(.v14)]`。公开 target 为 `COilFind`、`OilFindCore`、`OilFindApp`（library）、`OilFind`（executable）与 `oilfind-cli`，另有核心与应用界面两个测试 target；应用界面测试依赖 `OilFindApp`。应用 bundle id 为 `com.oiloil.find`。

## 开放核心与应用扩展

`Pro/` 是可选的独立私有仓库，不在本公开仓库内，公开 Git 通过 `/Pro/` 忽略它。manifest 用 `Context.packageDirectory` 检测私有模块目录，并通过 `Context.environment` 读取 `OILFIND_FREE=1`，决定是否加入私有 target 与其测试。没有私有模块或显式设置该变量时构建免费版；免费目标的编译标记防止旧构建缓存中的模块影响条件导入。

依赖方向是私有扩展依赖公开应用库与核心。公开库不得依赖或引用私有模块；只有 `Package.swift` 与 `Sources/OilFind/main.swift` 可以提及私有 target。入口只导入模块并调用 `Application.run`，根据构建条件传入可选扩展。

`ApplicationExtension` 提供启动、退出、设置分区、URL、语言及额外搜索来源接口；`searchSources()` 返回来源快照，`onSearchSourcesChange` 通知来源增减、上下线与索引变动。DEBUG 下另有参数预处理方法，让扩展解析并移除自己的调试参数。应用库不理解私有功能状态。公开「外置磁盘」分区放在「索引范围」之后；扩展设置分区放在「外置磁盘」之后、「排除的文件夹」之前；语言变化即时传递，URL 交给扩展处理，无扩展时无操作。扩展只在主线程提交来源快照，功能状态判断不进入扫描或搜索热路径。

`ApplicationExtension.supplementarySearchProvider` 是可选的中性补充搜索接口。宿主在主线程捕获查询、选项与来源，扩展返回可并行执行的工作；补充命中只引用来源 ID 和条目 ID，并可提供延迟生成的附加说明、高亮范围与缩略图标记。名称结果先提交，补充结果按相同查询代次去重后追加；相关度排序保持已显示的名称顺序，其他排序使用相同文件键。刷新时若选中项只在补充结果中，保留当前快照直到两路搜索完成；停用提供方时立即撤下其命中。来源版本不一致和过期查询均不能提交。宿主传递来源变化与可见输入活动；公开库不解释提供方的产品状态或工作内容。

`Searcher.withEntryPredicates` 为同步回调提供按输入顺序编译的条目谓词，复用名称搜索的过滤和路径规则，统一持读锁，不改变原名称搜索计划的执行顺序。结果行附加说明只在渲染时生成，缩略图在图标队列从第一帧读取并按路径与修改时间缓存。

免费版验证使用 `OILFIND_FREE=1 swift build` 与按需筛选的 `swift test`。`Tests/Scripts/test_open_core.py` 检查公开 Git 未追踪 Pro 文件、代码中的私有 target 名称只出现在 manifest 和组装入口，并在 CI 执行。

`AdditionalSearchProvider` 向现有分类栏提供一个额外分类，并返回带稳定身份、展示字段与独立动作的非文件结果。“全部”并行搜索文件和扩展结果，具体文件分类不查询扩展，额外分类只查询扩展。所有结果共用 ResultsView 的行、滚动、选择、刷新与键盘行为，没有独立范围切换或“显示更多”。结果完整返回，表格按需渲染可见行；按现有排序规则合并，非文件结果无法进入文件路径、拖拽、预览或删除动作。新查询按同一代次提交；提供方失效立即撤下其分类与结果。DEBUG 快照通过 `--filter additional` 验证额外分类，私有数据参数由扩展处理并移除。

本地 AI 话题搜索属于免费开源应用，源码在 `Sources/OilFindApp/AITopics/`，测试在 `Tests/OilFindUITests/AITopic*`，资源在应用自己的资源包。`AppDelegate` 管理索引生命周期，搜索和免费设置共用同一管理器，不依赖授权或私有扩展。关闭话题开关撤下分类和命中，退出取消后台任务。来源、增量同步、压缩索引和 CPU 预算见 [AI_TOPICS.md](AI_TOPICS.md)。

## 索引存储 IndexStore

全部数组用 `malloc/realloc` 管理，按条目下标并列存放（SoA）。

| 数组 | 类型 | 长度 | 含义 |
| --- | --- | --- | --- |
| `nameOff` | UInt32 | count + 1 | 名称在 `names` 中的起始偏移；`nameOff[count] == namesLen` |
| `parent` | UInt32 | count | 父条目下标；根条目指向自己 |
| `sizeC` | UInt32 | count | 压缩后的文件大小 |
| `mtime` | UInt32 | count | 修改时间，Unix 秒，越界截断到 0...UInt32.max |
| `flags` | UInt8 | count | 标志位 |
| `depth` | UInt8 | count | 绝对路径的组件数，`/` 为 0，上限 255 |
| `kind` | UInt8 | count | 类型分类 |
| `names` | UInt8 | namesLen | 全部名称的 UTF-8 字节，按条目顺序首尾相接，无分隔符 |
| `altOff` | UInt32 | altCount + 1 | 备用搜索键的偏移 |
| `altOwner` | UInt32 | altCount | 备用搜索键所属的条目下标 |
| `altNames` | UInt8 | altLen | 备用搜索键字节 |
| `table` | UInt32 | max(1024, count × 5 / 4) | (父下标, 名称) → 条目下标 的开放寻址哈希表，空槽为 0xFFFFFFFF |

另有标量：`caseSensitiveNames`（扫描卷的名称比较方式）、`configFingerprint`（配置指纹）、`fsEventsUUID`（FSEvents 流 UUID）、`rootPath`（扫描根的绝对路径，整盘索引为 `/`）、`homeIndex`（当前用户主目录的条目下标，不存在为 0xFFFFFFFF）、`liveCount`、`deletedCount`、`version`（每批变更加一）、`lastEventId`、`scanFinishedAt`。

### 不变量

1. 条目 0 是扫描根，名称为空。
2. 对所有 i > 0，`parent[i] < i`。
3. 条目 i 的名称正好是 `names[nameOff[i] ..< nameOff[i+1]]`。
4. 一个 store 对象生命周期内下标不变。删除只打墓碑标志；压实会生成新的 store 对象。
5. 名称统一为 NFC。含非 ASCII 字节的名称入库前做 `precomposedStringWithCanonicalMapping`。
6. 读操作持读锁，写操作持写锁（`pthread_rwlock_t`）。持锁期间不做文件 I/O。

### 标志位

| 位 | 名称 | 含义 |
| --- | --- | --- |
| 0x01 | dir | 目录 |
| 0x02 | symlink | 符号链接（不跟随） |
| 0x04 | hidden | 名称以 `.` 开头，或带 `UF_HIDDEN` |
| 0x08 | deleted | 墓碑 |
| 0x10 | noise | 位于噪声区域内（从祖先继承） |
| 0x20 | inPackage | 位于某个包的内部（从祖先继承） |
| 0x40 | package | 自身是包（目录且扩展名在包列表里） |
| 0x80 | userArea | 位于当前用户主目录之下（从祖先继承） |

「干净条目」定义：`userArea && !noise && !inPackage && !hidden`。

### 大小压缩

```
encode(size): size < 0x8000_0000 ? UInt32(size) : 0x8000_0000 | min(size >> 12, 0x7FFF_FFFF)
decode(c):    c & 0x8000_0000 == 0 ? UInt64(c) : UInt64(c & 0x7FFF_FFFF) << 12
```

目录的大小记 0。

### kind 取值

| 值 | 名称 | 判定 |
| --- | --- | --- |
| 0 | other | 其余 |
| 1 | folder | 目录且不是包 |
| 2 | app | 扩展名 `app` 的包 |
| 3 | document | pdf doc docx xls xlsx ppt pptx pages numbers key txt md markdown rtf rtfd csv tsv epub mobi odt ods odp tex log |
| 4 | image | png jpg jpeg gif heic heif webp bmp tiff tif svg psd ai sketch fig raw cr2 cr3 nef arw dng ico icns avif |
| 5 | video | mp4 mov mkv avi wmv flv webm m4v mpg mpeg 3gp rmvb |
| 6 | audio | mp3 wav flac aac m4a ogg wma aiff aif opus mid midi caf |
| 7 | code | swift c h m mm cpp hpp cc js jsx mjs cjs ts tsx py rb go rs java kt php html htm css scss less vue svelte astro sh zsh bash json yaml yml toml xml sql lua dart cs r pl gradle plist ipynb |
| 8 | archive | zip rar 7z tar gz bz2 xz tgz zst dmg iso pkg jar war apk ipa |

扩展名取最后一个 `.` 之后的部分，长度 1...8，ASCII 小写后打包成一个 UInt64 作为查表键。包（除 app 外）的 kind 按扩展名查表，查不到为 other。

### 包扩展名

```
app bundle framework plugin kext appex xpc prefpane qlgenerator mdimporter saver component
vst vst3 photoslibrary musiclibrary tvlibrary fcpbundle imovielibrary xcodeproj xcworkspace
playground xcarchive dsym rtfd scptd lproj logicx band screenstudio pages numbers key
```

`pages`、`numbers`、`key` 只在条目是目录时才算包。`lproj` 算包是为了让本地化资源不干扰结果。

### 噪声规则

目录 D 满足以下任一条件时，D 的所有后代带 `noise`：

- D 的名称在此列表中：`node_modules .git .svn .hg __pycache__ .venv venv site-packages Pods DerivedData .gradle .npm .pnpm-store .yarn .cache .cargo .rustup .Trash Caches Cache .next .nuxt bower_components .idea .build .swiftpm CMakeFiles .tox .mypy_cache .pytest_cache .terraform`
- D 带 `hidden`
- D 的深度为 1 且名称是 `System private usr bin sbin opt Library cores` 之一
- D 的名称是 `Library`，深度为 3，且祖父目录名称是 `Users`

`noise`、`inPackage`、`userArea` 都沿父子关系向下继承。主目录条目自身不带 `userArea`，它的后代带。

## 默认排除

排除的目录不进索引、不下探，FSEvents 中位于其下的事件直接丢弃。

绝对路径（`~` 为当前用户主目录）：

```
/System/Volumes
/Volumes
/dev
/cores
/.vol
/private/var/folders
/private/var/db
/private/var/vm
/private/var/run
/Library/Caches
~/Library/Caches
~/.Trash
```

任意层级的目录名：

```
.Spotlight-V100 .fseventsd .DocumentRevisions-V100 .TemporaryItems .Trashes .MobileBackups
```

默认索引范围由四个默认关闭的设置开关控制：

- `indexDependencyDirs`：依赖与构建目录，按 `IndexConfig.dependencyNames` 的目录名集合排除。
- `indexPackageContents`：包自身可搜索，默认不深入包内部。
- `indexUserLibrary`：默认跳过用户 `Library` 的直属文件和大部分子目录；`Mobile Documents` 与 `CloudStorage` 保留，但受限模式仍排除它们。
- `indexSystemDirs`：默认跳过 `/Library`、`/usr`、`/bin`、`/sbin`、`/private`、`/opt` 及 `/System` 的直属文件和大部分子目录；`/System/Applications` 保留。

这些开关不取消默认的固定排除或设备规则。

设备规则：只下探 `st_dev` 属于 {`/` 的设备, `/System/Volumes/Data` 的设备} 的目录。扫描根不是 `/` 时，只允许扫描根自身的设备。

云端占位目录：带 `SF_DATALESS` 标志的目录入索引但不下探，避免触发下载。

受限模式（没有完全磁盘访问权限时）额外排除：

```
~/Library/Containers
~/Library/Group Containers
~/Library/Daemon Containers
~/Library/Mobile Documents
~/Library/CloudStorage
```

`IndexConfig` 持有根路径、两类排除列表、四个索引范围开关、是否受限模式、用户追加的排除路径与 `excludedExtensions`，并提供 `fingerprint: UInt64`（对上述内容做稳定哈希）。指纹变化意味着在线来源的已保存索引作废并自动重建。空扩展名集合沿用原指纹，避免无配置时重建。

用户可在「排除的文件类型」设置扩展名，默认空集合。取文件名称最后一个 `.` 后的部分，不区分大小写；目录和目录包自身不受影响。扫描、直接 FSEvents 与实时子树扫描都在入库前执行相同规则；无配置时跳过扩展名计算，常见 ASCII 扩展名复用 `Classifier.extensionKey` 的 UInt64 键，长扩展名和非 ASCII 扩展名使用预编译的 Unicode 标量规则比较 UTF-8，不逐项创建 String 或分配堆内存。输入仅在回车或失焦时提交，去掉前导点、按空白和逗号分词、转小写并去重，规范化也保留原生撤销记录。

`SettingsPreferences` 保存全局扩展名集合并通知各 `IndexManager`（可注入独立偏好或禁用共享偏好），所以启动卷与扩展提供的卷索引遵守同一排除设置。在线来源重建；离线来源从原目录快照重新载入，在内存中排除相应文件，不扫描、不覆盖原文件。格式 3 的预留头字段（偏移 120）保存不含扩展名的范围指纹，用于识别只有文件类型配置变化的离线目录；旧目录仍兼容。离线目录未曾保存的文件需在卷重新连接并重建后补齐。

## 线程模型

| 线程 | 职责 |
| --- | --- |
| 主线程 | 界面、结果渲染（读锁内取单行数据） |
| 搜索队列 | 串行，userInteractive；内部用 `DispatchQueue.concurrentPerform` 分块并行 |
| 扫描线程 | 应用后台完整扫描最多 2 个，utility 优先级；独立扫描器默认使用 `activeProcessorCount` |
| 事件队列 | 串行，utility；FSEvents 回调与批量应用变更 |
| 保存队列 | 串行，background |

新查询到来时取消正在执行的旧查询：搜索函数接收 `isCancelled: () -> Bool`，每处理完一个分块检查一次。

宿主通过中性的 `SupplementarySearchProvider.backgroundIndexingChanged` 通知补充搜索提供者主索引正在载入、扫描或重建，便于后台内容处理让出资源。补充命中可携带 `sourceVersion`，合并时必须与名称搜索结果的来源版本一致，避免把旧内容绑定到变化后的文件条目。

## 结果的有效性

`SearchResult` 强引用它所来自的 store。全量重扫或压实后 `IndexManager` 换上新的 store 对象，界面收到通知后重新执行当前查询，旧 store 随旧结果一起释放。

查询、类型与排序不变时，所有被动刷新保持精确像素偏移；被动重试按查询原文、分类和排序与当前结果快照比对，不因前序请求仍在途而重置视口。滚动、惯性滚动和拖动期间合并并延迟刷新。选择通过缓存的文件身份保持，文件删除后落到原位置相邻行而不滚动；列表变短时保留足够的文档高度，避免被新底部钳制。仅键盘导航、新查询、类型和排序变化会主动滚动。面板打开或查询编辑后为输入状态，空格正常输入；键盘导航或鼠标选行后为浏览状态，默认按空格切换 Quick Look，⌘Y 始终可用。组字时按键交给输入法，预览中的方向键更换文件、Esc 只关闭预览。

## 多来源与任意卷索引

`SearchSource` 以稳定的 `id` 标识来源，携带显示名、在线状态和 store。`SearchHit` 保存来源下标与条目下标，另有可选的命中原因字段；条目下标只在对应 store 内有效。`MultiSearchResult` 强引用所有来源及各来源的 `SearchResult`。各来源并行执行原搜索器，各自保留结果缓存和完整的增量收窄候选；合并在读锁内比较分数、名称字节、时间或大小，平分时按来源顺序与条目下标决定顺序。只有启动盘时，应用直接执行原 `Searcher` 和缓存路径。

应用提交查询、来源快照、结果和统计时使用同一查询代次。来源更新使过期查询失效；选择通过来源 ID 和 store 内下标保持，store 替换时才按原路径解析。离线行名称变淡、路径标注未连接；打开、Finder 定位和预览提示来源未连接，复制仍可用，拖动和移到废纸篓禁用。操作开始前再次核对实时来源，避免旧结果执行到刚拔掉的卷。

`IndexManager` 的可选 `volumeUUID` 使配置指纹与卷身份绑定，不因挂载路径变化作废；载入时重设 store 根路径。每个来源使用独立的本机索引文件，`startOffline()` 只后台载入目录，不启动扫描或 FSEvents。在线卷使用 `FSEventStreamCreateRelativeToDevice`，将设备相对事件路径还原到当前挂载点，并兼容本机回调返回的绝对挂载路径；保存该设备的事件位置与日志 UUID。日志 UUID 不同、游标超出设备历史或日志不可用时重新扫描；事件丢失和根变化也触发恢复扫描。每次全量扫描或恢复扫描都先启动 SinceNow 实时流，再读取目录；按路径合并扫描期间的事件，缓冲上限为 8 MiB。旧流的排队回调通过代次隔离，扫描完成后沿用新流，避免再次回放同一段丢失历史而连续重扫。新流真正丢失事件或缓冲超限仍触发下一轮恢复；未解决丢失前不推进旧目录的持久化游标，替换目录在发布前完成可用缓冲的对账。扫描器与事件子树更新器都支持取消，文件描述符关闭与系统调用同步，避免句柄重用竞态。卷发现与推出前通知由公开应用库实现，核心只负责取消、停止和保存。

公开 `ExternalDriveCatalog` 免费管理当前连接的本地、可见、非启动卷，保留 M21 的 UUID 识别、过滤与安全推出规则。文件系统不提供卷 UUID 时（如 Tuxera NTFS），改用所在分区的 UUID；两者都没有的卷不索引。总开关默认打开；设置和目录继续使用 `~/Library/Application Support/Oil Find/external-drives/drives.json` 与 `<UUID>.oilfind`，升级不迁移或重写目录。推出审批同步停止整盘或指定分区，并立即撤下在线来源；启动时未连接的目录不载入。重新挂载沿用目录与设备事件游标，有效历史只补齐变化，无历史按核心规则重扫。逐盘关闭或移除会删除该盘目录，移除后的已挂载卷直到下一次连接才重新加入。

`ExternalDriveCatalogReading` 只向扩展提供已知磁盘身份、启用与连接状态、目录 URL 和主线程变化通知。公开层不加载离线来源；可选扩展独立载入未连接盘的本机目录，通过现有 `searchSources()` 提供来源。重新连接、移除或关闭时撤下对应离线来源，宿主合并启动卷、公开在线卷与扩展来源。

## 查询语法与诊断

空格是 AND，`|` 是同一子句里的 OR，OR 两侧可以有空白；不支持括号布尔表达式。含 `/` 的词按路径组件匹配，可组合名称、操作符。`src/` 匹配目录后代，`/src/main` 匹配 src 下以 main 开头的条目。

输入先执行粘贴归一化（去整体引号、file URL 百分号解码、Shell 转义、扩展名后的行列后缀）。含空格的整段路径只在实际存在时作为一个路径词：先查当前索引，未命中时在读锁外最多 stat 一次；不存在时按空格分词。`Query.raw` 是归一化文本。

`!词` 排除文件名包含该词的条目，以及任意上级文件夹名称与该词完全相同（不区分大小写）的条目；上级检查在正向条件通过后执行，使用字节与 parent 链，不创建 String 或逐项分配。单名称保持原有 C 批量评分；名称加 ASCII 名称否定也批量评分，再只检查匹配候选的否定条件。`!path:词` 仍按路径包含匹配，`!src/` 按路径组件排除；拼音匹配用于名称，上级名称按实际名称精确比较。`file:词` / `folder:词` 正向单原子展开为名称 AND 类型筛选，OR 和取反时保持组合原子。

类型为 folder、app、doc、image、video、audio、code、archive；CLI 的 `--kind` 还接受 0…8，非法值报错并非零退出。其余语法：双引号、`*` / `?`、`ext:`、`file:`、`folder:`、`size:`、`dm:`、`path:`、`case:`、`regex:`，见 README。

解析返回可执行 Query 与结构化诊断。无效 regex、kind、size、dm 原子不阻断其他条件；仅无效条件时保留不可匹配的名称条件，不显示最近文件。编辑器通过 UTF-16 光标范围和组字状态延迟诊断，光标仍在词内（含词末）或组字时不报告。诊断、结果与当前查询一起提交；无结果时显示诊断空状态，有结果时底栏显示第一条诊断。⌘/ 打开/关闭语法速查，Esc 先关闭速查；内容与官网语法表逐字一致。

## 未覆盖统计

扫描与增量更新按权限（EPERM/EACCES）、四个范围开关、用户排除、SF_DATALESS 云端目录、/Volumes 下真实挂载点聚合。排除的文件类型单独计数，并可在单路径检查中解释其扩展名。统计单位是实际遇到的被跳过入口，不枚举其后代；增量更新累加观察次数，重扫重置。每类最多 5 个不同示例，满额后只增加计数，路径不写日志。受限配置的额外权限排除归入没有权限。范围排除以配置检查优先匹配的原因计一次；包自身保持可搜索，其未深入内部计作包入口。

统计归属 IndexStore，跟随扫描替换、压实与版本保存；索引格式 3 在原数组后附加有长度上限的统计 JSON，兼容读取格式 2（统计为空），只保留一份索引。设置只展示非零行，范围行展开后按开关显示示例；卷统计按当前挂载点刷新，排除在线且已有索引的来源根路径，不改写 store 中的统计。单路径检查优先交给已提供的来源的中性 `SearchSource.explain(path:)` 回调，限定在该来源根路径内并使用自身索引配置；已知但未连接且没有来源的磁盘显示名称与未连接原因；其余路径由启动卷解释，未接入的外置磁盘和网络卷归为不在索引范围内。磁盘检查在索引锁外执行。

## 更新

发布说明唯一来源为 `site/content/releases.ts`，版本倒序排列，官网 `/changelog` 与 `/en/changelog` 直接读取。更新清单由打包流程从 zip 的实际大小、SHA-256 与当前发布说明生成；缺少说明或对应签名身份时失败。旧 `latest.json` 只向旧客户端提供自签桥接版，桥接及后续版本使用 `latest-v2.json`。两份清单均为静态 HTTPS 资源，`Cache-Control: no-cache`，zip 沿用下载目录缓存。应用不使用 Sparkle 或第三方更新包。

`OilFindCore/Update` 提供语义版本、清单、偏好、网络、安装与重启类型。版本遵守 SemVer，预发布版本低于正式版，忽略版本元数据；仅语义版本相同时比较 build。最低系统要求高于当前系统时不提示。`automaticUpdates` 默认为 true；启动 30 秒后检查一次，随后每 24 小时检查。`skippedUpdateVersion` 仅阻止该版本的自动提示，不影响手动检查。网络失败自动检查静默，手动检查报告原因。

版本检查只有一个 GET 请求，使用临时 URLSession，禁用缓存、cookie 和凭证，不携带设备标识、语言或本机路径；User-Agent 为 `OilFind/<版本>`。桥接及后续正式应用的清单地址固定为 `https://find.oiloil.org/updates/latest-v2.json`，旧版继续使用 `latest.json`；仅接受 HTTPS 下载与清单同一主机的 zip，不跟随重定向。调试版不执行更新检查；快照与临时目录端到端演练入口仅在 DEBUG 编译，正式版没有清单地址覆盖入口。

用户确认安装后，URLSession 下载到临时目录并报告进度；流式校验大小与 SHA-256。在当前应用旁建立同卷、0700 权限的临时工作目录，检查压缩包路径与符号链接后用 `ditto -x -k` 解压。Security 从 `SecCodeCopySelf` 取得当前运行代码，再取得其 designated requirement；新包必须签名有效且满足该要求，或满足固定为 bundle id `com.oiloil.find`、Team ID `4NZ3X494AF` 的 Apple Developer ID requirement。两条路径都使用严格、全架构与嵌套代码校验。Info.plist 的 bundle id 必须为 `com.oiloil.find`，版本高于当前并与清单一致。

安装先记录收据，移动当前应用到工作目录的 `previous.app`，再把新应用移到原位置。第二次移动失败立即还原备份；如果还原本身发生文件系统错误，则保留备份，不删除工作目录。当前应用或所在目录不可写时停止，不尝试提权。文件操作与签名校验通过协议注入，所有校验发生在替换之前。

替换后启动分离的等待进程，以位置参数传入路径，等待当前进程退出再用 `open -n -W` 打开原位置的新应用；当前进程正常退出时仍执行索引保存。新进程尽早记录 PID，启动完成后按匹配目标路径、版本和 build 的收据写入独立的 `launch-confirmed` 标记，等待进程收到确认后删除备份与临时目录。清理失败不影响已确认启动的新应用，下次启动再清理。等待进程启动失败时应用还原旧包；`open` 失败、新进程提前退出或 60 秒内没有启动确认时，等待进程停止未完成启动的新进程，还原并重开旧包。旧包按失败标记显示原因并清理临时目录。下载与校验失败清理临时文件，替换失败保留可用应用与必要备份。

`UpdateManager` 在主线程拥有检查、可更新、下载、安装、最新和失败状态；网络与安装不阻塞界面，重复操作在处理中禁用。下载与安装期间禁止提前退出，启动等待进程后才允许正常退出；下载文件在退出前显式清理，不依赖异步任务的 defer。菜单显示可用版本与下载进度，更新窗口复用同一状态，设置通用区域提供自动检查开关、提示、手动检查和当前版本。双语界面文案集中在 `Sources/OilFindApp/L10n.swift`。


## 应用与官网

Oil Find 的公开核心与应用库使用 MIT 许可证，免费搜索始终可用。公开应用库不包含私有产品状态、设备身份或授权网络请求，可选功能通过 ApplicationExtension 接入。旧版授权清理启动时静默尽力执行一次，失败不影响免费功能。

`AppLanguage` 管理系统默认、简体中文和英文三种语言选择；语言偏好保存在 UserDefaults，`Sources/OilFindApp/L10n.swift` 是免费应用界面文案的唯一来源。语言变化通知搜索面板、菜单、欢迎页、设置及更新窗口即时重新显示文案。

`site/` 是 Next.js App Router、React 和 TypeScript 官网，使用 pnpm 开发，运行时依赖为 `next`、`react`、`react-dom`、`stripe`；Stripe SDK 用于官网授权接口。npm 与 pnpm 锁文件保持一致。中文首页为 `/`，英文首页为 `/en`，更新日志位于 `/changelog` 与 `/en/changelog`。官网的授权相关页面与接口由官网任务维护，公开应用库不依赖其内部实现。

版本与 build 来自 `Resources/Info.plist`。`scripts/build-app.sh --debug` 打包的调试版只允许 `--snapshot` 和显式受控测试入口，普通启动在创建索引或文件监控之前以状态 2 退出。需要文件结果的快照必须提供 `--db` 测试索引，不再默认读取真实用户索引。直接分发的 Debug 包使用独立的 `com.oiloil.find.debug` 身份、临时签名且不注册正式 URL scheme。Debug 打包和 CI 会在隔离用户目录、禁止真实用户目录、挂载目录、网络及 FSEvents 服务访问的子进程中验证启动拒绝和快照退出，测试超时会回收自身进程。正式版没有快照入口。正式版在签名前移除包含本机源码路径的调试符号；调试版保留调试信息。`scripts/package.sh` 生成版本安装包、通用下载包与更新清单，不执行部署。

更新端到端演练使用系统临时目录内的独立副本。由于日常 Debug 包使用独立身份，演练 fixture 需要设回正式测试标识 `com.oiloil.find` 并重新签名，以检验更新器的正式身份约束；演练入口仍会核验应用与输出路径位于临时目录。

应用资源包放在 `Contents/Resources`。AI 图标显式查找安装后的资源目录及 SwiftPM 运行目录，资源缺失时使用应用图标或系统图标；不调用可能回退到开发机绝对路径并触发 fatalError 的 `Bundle.module`。打包在生成更新清单前运行 `Tests/Scripts/test_packaged_launch.py`：从最终 zip 解压，禁止访问所有 `.build` 目录、真实用户目录、钥匙串服务及网络，强制开启 AI 来源，并检查新进程提交更新器的启动确认后仍存活。CI 同时检查免费正式应用的隔离启动。

开发机已有运行实例时，可用 `OILFIND_ISOLATED_LAUNCH_CHECK=1 scripts/package.sh`：先验证原始安装包的签名、公证与 Gatekeeper，再为解压后的临时启动副本分配随机 bundle id 并临时签名。这样可验证正式资源布局与启动确认，同时保留用户当前实例。默认检查与 CI 使用安装包原始身份启动。
