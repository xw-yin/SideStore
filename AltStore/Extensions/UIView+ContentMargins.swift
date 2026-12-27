//
//  UIView+ContentMargins.swift
//  AltStore
//

@preconcurrency import UIKit

extension UIView
{
    static let maxContentMargin: CGFloat = 20
    
    static func contentMargins(from reference: UIView) -> (left: CGFloat, right: CGFloat)
    {
        #if os(tvOS)
        // tvOS overscan margins are far larger than the iOS cap below.
        return (reference.layoutMargins.left, reference.layoutMargins.right)
        #else
        if UIDevice.current.userInterfaceIdiom == .phone
        {
            // Fork-verified phone layout: cap the total margin at the portrait
            // value so the landscape safe area doesn't inset cards twice.
            let margin = min(max(reference.layoutMargins.left, reference.layoutMargins.right), maxContentMargin)
            return (margin, margin)
        }
        
        let safe = reference.safeAreaInsets
        let left = safe.left + min(max(reference.layoutMargins.left - safe.left, 0), maxContentMargin)
        let right = safe.right + min(max(reference.layoutMargins.right - safe.right, 0), maxContentMargin)
        return (left, right)
        #endif
    }
    
    // My Apps and News size their rows within the collection view's Browse margins.
    // Keep card padding inside the card, without another gutter on the row.
    static func listMargins(from reference: UIView) -> (left: CGFloat, right: CGFloat) {
        #if os(tvOS)
        return contentMargins(from: reference)
        #else
        return (0, 0)
        #endif
    }

    func applyListMargins(from reference: UIView) {
        let margins = Self.listMargins(from: reference)
        self.insetsLayoutMarginsFromSafeArea = false
        self.preservesSuperviewLayoutMargins = false
        self.layoutMargins.left = margins.left
        self.layoutMargins.right = margins.right
        if let cell = self as? UICollectionViewCell {
            cell.contentView.insetsLayoutMarginsFromSafeArea = false
            #if os(iOS)
            cell.contentView.preservesSuperviewLayoutMargins = false
            cell.contentView.layoutMargins.left = 0
            cell.contentView.layoutMargins.right = 0
            #endif
        }
    }

    func applyHorizontalMargins(from reference: UIView)
    {
        self.insetsLayoutMarginsFromSafeArea = false
        self.preservesSuperviewLayoutMargins = false
        let margins = Self.contentMargins(from: reference)
        self.layoutMargins.left = margins.left
        self.layoutMargins.right = margins.right
        
        if let cell = self as? UICollectionViewCell
        {
            cell.contentView.insetsLayoutMarginsFromSafeArea = false
        }
    }
}

extension UICollectionView
{
    func configureBrowseMargins() {
        #if os(iOS)
        insetsLayoutMarginsFromSafeArea = false
        directionalLayoutMargins.leading = UIView.maxContentMargin
        directionalLayoutMargins.trailing = UIView.maxContentMargin
        #endif
    }

    func applyBrowseInsets(from reference: UIView, insets: UIEdgeInsets) {
        var target = insets
        #if os(iOS)
        let margins = UIView.contentMargins(from: reference)
        // My Apps lets UIKit add safe areas for pull-to-refresh. News manages its own.
        let automatic = contentInsetAdjustmentBehavior == .always ? safeAreaInsets : .zero
        target.left = margins.left - automatic.left
        target.right = margins.right - automatic.right
        #endif
        if contentInset != target { contentInset = target }
    }

    var availableItemWidth: CGFloat {
        max(self.bounds.width - self.adjustedContentInset.left - self.adjustedContentInset.right, 1)
    }
}

extension UIViewController
{
    func applyPhoneTitleMargin()
    {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .phone, let navigationBar = self.navigationController?.navigationBar else { return }
        if navigationBar.layoutMargins.left != 20 { navigationBar.layoutMargins.left = 20 }
        #endif
    }
}
