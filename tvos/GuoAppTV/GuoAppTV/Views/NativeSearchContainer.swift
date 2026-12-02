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
        // 搜索框配色与全 App 一致（暖白文字 / 暖近黑背景）：系统默认是浅底深字，
        // 在深色页面上字和背景贴在一起看不清。先设 placeholder 文字，再按它生成配色，
        // 否则 attributedPlaceholder 会被后写入的纯文本 placeholder 覆盖掉。
        searchController.searchBar.placeholder = prompt
        searchController.searchBar.keyboardAppearance = .dark
        searchController.searchBar.tintColor = UIColor(TVTheme.textPrimary)
        let barAppearance = UIBarAppearance()
        barAppearance.configureWithOpaqueBackground()
        barAppearance.backgroundColor = UIColor(TVTheme.background)
        searchController.searchBar.standardAppearance = barAppearance
        searchController.searchBar.scrollEdgeAppearance = barAppearance
        let field = searchController.searchBar.searchTextField
        field.defaultTextAttributes[.foregroundColor] = UIColor(TVTheme.textPrimary)
        field.attributedPlaceholder = NSAttributedString(
            string: prompt,
            attributes: [.foregroundColor: UIColor(TVTheme.textTertiary)]
        )
        searchController.searchBar.autocorrectionType = .no
        searchController.searchBar.spellCheckingType = .no
        searchController.searchBar.autocapitalizationType = .none
        context.coordinator.searchController = searchController
        context.coordinator.resultsController = resultsController
        let container = SearchContainerViewController(searchController: searchController)
        container.view.backgroundColor = UIColor(TVTheme.background)
        container.resultsHost = resultsController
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
        guard let searchController, let resultsView = resultsHost?.viewIfLoaded,
              resultsView.window === view.window
        else {
            focusGuide.isEnabled = false
            return
        }
        let barFrame = view.convert(searchController.searchBar.frame, from: searchController.searchBar.superview ?? view)
        let resultsFrame = view.convert(resultsView.bounds, from: resultsView)
        // 引导条铺在搜索栏和结果区之间：顶到搜索栏底部，盖住结果区顶部一小条。
        focusGuide.frame = CGRect(
            x: resultsFrame.minX,
            y: barFrame.maxY,
            width: resultsFrame.width,
            height: max(1, resultsFrame.minY - barFrame.maxY)
        )
        focusGuide.destination = resultsView
        focusGuide.isEnabled = true
    }
}
