import SwiftUI

struct AppNavigationView<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }
                .navigationViewStyle(.stack)
        }
    }
}

extension View {
    @ViewBuilder
    func appDestination<Item: Hashable, Destination: View>(
        item: Binding<Item?>, @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        let isPresented = Binding(
            get: { item.wrappedValue != nil },
            set: { if !$0 { item.wrappedValue = nil } }
        )
        if #available(iOS 17.0, *) {
            navigationDestination(item: item, destination: destination)
        } else if #available(iOS 16.0, *) {
            navigationDestination(isPresented: isPresented) {
                if let value = item.wrappedValue { destination(value) }
            }
        } else {
            background {
                NavigationLink(isActive: isPresented) {
                    if let value = item.wrappedValue { destination(value) }
                } label: {
                    EmptyView()
                }
                .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    func appSheetHeight(allowsLarge: Bool) -> some View {
        if #available(iOS 16.0, *) {
            presentationDetents(allowsLarge ? [.medium, .large] : [.medium])
        } else {
            self
        }
    }

    @ViewBuilder
    func onValueChange<Value: Equatable>(of value: Value, perform action: @escaping (Value) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            onChange(of: value) { _, newValue in action(newValue) }
        } else {
            onChange(of: value, perform: action)
        }
    }
}

struct SearchEmptyView: View {
    let query: String

    var body: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView.search(text: query)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .accessibilityHidden(true)
                Text("没有搜索结果")
                    .font(.headline)
                Text("未找到与“\(query)”匹配的内容。")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
