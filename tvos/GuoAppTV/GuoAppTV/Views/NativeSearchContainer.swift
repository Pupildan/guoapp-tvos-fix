import SwiftUI
import UIKit

/// tvOS 原生搜索界面（UIKit 的 UISearchController + UISearchContainerViewController）：
/// 顶部搜索框与键盘，下方是 SwiftUI 的结果视图，联想词显示在键盘旁。
///
/// 不用 SwiftUI 的 `.searchable`：它会把绑定的文字回写进搜索框，用 iPhone 输入中文时
/// 回写会打断输入法的组字（拼音候选消失、字母重复成「ww」）。这里只读搜索框、从不回写
///（唯一的写入是用户选了联想词）。组字在 iPhone 上进行，电视端只收到上屏的文字。
struct NativeSearchContainer<Results: View>: UIViewControllerRepresentable {
    let model: SearchModel
    let suggestions: [String]
    let prompt: String
    @ViewBuilder let results: () -> Results

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIViewController(context: Context) -> SearchContainerViewController {
        let resultsController = UIHostingController(rootView: results())
        resultsController.view.backgroundColor = .clear
        let searchController = UISearchController(searchResultsController: resultsController)
        searchController.searchResultsUpdater = context.coordinator
        searchController.obscuresBackgroundDuringPresentation = false
        // 搜索框配色与全 App 一致（暖白文字 / 暖近黑背景）：系统默认在深色页面上字和背景
        // 贴在一起看不清。tvOS 的 UISearchBar 没有 iOS 那套 standardAppearance /
        // searchTextField API，只能用 barStyle + 深色键盘 + 染色，再把搜索框里的
        // UITextField（视图树里找）文字与占位符上色。
        let searchBar = searchController.searchBar
        searchBar.placeholder = prompt
        searchBar.keyboardAppearance = .dark
        searchBar.tintColor = UIColor(TVTheme.textPrimary)   // 光标 / 选中色
        searchBar.autocorrectionType = .no
        searchBar.spellCheckingType = .no
        searchBar.autocapitalizationType = .none
        context.coordinator.searchController = searchController
        context.coordinator.resultsController = resultsController
        let container = SearchContainerViewController(searchController: searchController)
        container.view.backgroundColor = UIColor(TVTheme.background)
        container.resultsHost = resultsController
        // 搜索框这时还没进视图层级，拿不到内部的 UITextField；等一帧再上色。
        container.styleSearchFieldIfNeeded()
        return container
    }

    func updateUIViewController(_ container: SearchContainerViewController, context: Context) {
        context.coordinator.resultsController?.rootView = results()
        context.coordinator.apply(suggestions: suggestions)
    }

    @MainActor
    final class Coordinator: NSObject, UISearchResultsUpdating {
        let model: SearchModel
        weak var searchController: UISearchController?
        var resultsController: UIHostingController<Results>?
        private var appliedSuggestions: [String] = []

        init(model: SearchModel) {
            self.model = model
        }

        func updateSearchResults(for searchController: UISearchController) {
            // 只读，不回写搜索框。
            model.update(text: searchController.searchBar.text ?? "")
        }

        /// 选了键盘旁的联想词：填进搜索框并搜索（这时没有在组字，写入是安全的）。
        func updateSearchResults(for searchController: UISearchController, selecting searchSuggestion: any UISearchSuggestion) {
            let text = searchSuggestion.localizedSuggestion ?? ""
            searchController.searchBar.text = text
            model.update(text: text)
        }

        func apply(suggestions: [String]) {
            guard suggestions != appliedSuggestions, let searchController else { return }
            appliedSuggestions = suggestions
            searchController.searchSuggestions = suggestions.prefix(8).map {
                UISearchSuggestionItem(localizedSuggestion: $0)
            }
        }
    }
}

extension SearchContainerViewController {
    /// 把搜索框里的 UITextField 文字染成暖白、占位符染成弱化色。
    /// tvOS 没有公开的 searchTextField，只能从搜索框视图树里递归找（找不到就静默跳过）。
    func styleSearchFieldIfNeeded() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let field = self.findTextField(in: self.searchController.searchBar) else { return }
            field.textColor = UIColor(TVTheme.textPrimary)
            field.keyboardAppearance = .dark
            if let placeholder = field.placeholder {
                field.attributedPlaceholder = NSAttributedString(
                    string: placeholder,
                    attributes: [.foregroundColor: UIColor(TVTheme.textTertiary)]
                )
            }
        }
    }

    private func findTextField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        for subview in view.subviews {
            if let field = findTextField(in: subview) { return field }
        }
        return nil
    }
}

/// 搜索容器：搜索页的结果放在独立的 UIHostingController 里，tvOS 的焦点引擎默认把它当成
/// 一块「不可进入」的区域——焦点停在搜索框 / 键盘上，按 ↓ 顶多在两者之间来回，下不到结果网格。
/// 这里在搜索栏下方铺一条焦点引导（UIFocusGuide），把向下的焦点动作重定向到结果视图，
/// 于是遥控器 ↓ 就能落到第一张海报上；↑ 回到搜索框仍是系统自带的行为。
final class SearchContainerViewController: UISearchContainerViewController {
    var resultsHost: UIViewController? {
        didSet { scheduleFocusGuideLayout() }
    }

    private let focusGuide = UIFocusGuide()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addLayoutGuide(focusGuide)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutFocusGuide()
    }

    /// 键盘出现 / 消失、结果区高度变化都会触发一次容器布局，这里跟着重算引导的位置。
    func scheduleFocusGuideLayout() {
        guard isViewLoaded else { return }
        view.setNeedsLayout()
        DispatchQueue.main.async { [weak self] in
            self?.layoutFocusGuide()
        }
    }

    private func layoutFocusGuide() {
        // 注意：UISearchContainerViewController.searchController 是非 Optional，不能 guard let 解包。
        let resultsView = resultsHost?.viewIfLoaded
        guard let resultsView, resultsView.window === view.window else {
            focusGuide.isEnabled = false
            return
        }
        let barFrame = view.convert(searchController.searchBar.frame, from: searchController.searchBar.superview ?? view)
        let resultsFrame = view.convert(resultsView.bounds, from: resultsView)
        // 引导条铺在搜索栏和结果区之间：顶到搜索栏底部，盖住结果区顶部一小条。
        // 用 self. 显式取属性：UILayoutGuide 有 frame 属性，但同作用域可能被 SwiftUI 式
        // 的 .frame 修饰符方法干扰，不加 self. 会被推断成方法调用而报错。
        self.focusGuide.frame = CGRect(
            x: resultsFrame.minX,
            y: barFrame.maxY,
            width: resultsFrame.width,
            height: max(1, resultsFrame.minY - barFrame.maxY)
        )
        // tvOS 的 UIFocusGuide 用 preferredFocusEnvironments 指定重定向目标（不是 iOS 的 destination）。
        focusGuide.preferredFocusEnvironments = [resultsView]
        focusGuide.isEnabled = true
    }
}
