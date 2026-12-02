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
/// 一块「不可进入」的区域——焦点在键盘上按 ↓ 下不到结果网格。
/// 这里在结果区正上方铺一条很窄的焦点引导（UIFocusGuide），把向下的焦点动作重定向到结果视图。
///
/// 两条必须遵守的规则（上一版踩过）：
/// 1. 不要重写 preferredFocusEnvironments 指向结果视图——那会在进页面时把焦点直接交给结果区，
///    搜索框拿不到焦点、无法输入。
/// 2. 引导条不要放在搜索栏正下方、也不要一进页面就启用——焦点从标签栏向下会先命中引导条，
///    直接跳过搜索框和键盘。引导条只在焦点「不在结果区里」时启用，且贴在结果区顶部，
///    这样搜索框 ↓ 先到键盘，键盘 ↓ 才被引导进结果；焦点进结果后引导条立刻停用，↑ 能回键盘。
final class SearchContainerViewController: UISearchContainerViewController {
    var resultsHost: UIViewController? {
        didSet { installFocusGuideIfNeeded() }
    }

    private let focusGuide = UIFocusGuide()
    private var guideInstalled = false
    /// 最近一次焦点所在的区域是否在结果视图里；只有不在时才允许引导向下。
    private var focusOutsideResults = true

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addLayoutGuide(focusGuide)
        focusGuide.isEnabled = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        installFocusGuideIfNeeded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        installFocusGuideIfNeeded()
    }

    /// 焦点变化时启停引导条：焦点在搜索框 / 键盘上时启用（↓ 能进结果），
    /// 焦点已经在结果区里时停用（↑ 不会被引导条拉住、能回键盘）。
    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        focusOutsideResults = !focusIsInResults(context.nextFocusedItem)
        if guideInstalled {
            focusGuide.isEnabled = focusOutsideResults
        }
    }

    private func focusIsInResults(_ item: UIFocusItem?) -> Bool {
        guard let view = item as? UIView, let resultsView = resultsHost?.viewIfLoaded else { return false }
        return view.isDescendant(of: resultsView)
    }

    /// 用 Auto Layout 约束给引导条定位（UIFocusGuide 的 frame 是只读的，只能靠约束）。
    /// 引导条贴在结果视图顶部上方，不进搜索栏与键盘之间的区域。
    private func installFocusGuideIfNeeded() {
        guard !guideInstalled,
              let resultsView = resultsHost?.viewIfLoaded,
              resultsView.window === view.window,
              searchController.searchBar.window != nil
        else { return }
        NSLayoutConstraint.activate([
            focusGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            focusGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            focusGuide.bottomAnchor.constraint(equalTo: resultsView.topAnchor),
            focusGuide.heightAnchor.constraint(equalToConstant: 8),
        ])
        focusGuide.preferredFocusEnvironments = [resultsView]
        focusGuide.isEnabled = focusOutsideResults
        guideInstalled = true
    }
}
