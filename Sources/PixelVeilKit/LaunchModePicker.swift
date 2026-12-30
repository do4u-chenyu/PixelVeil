import SwiftUI

/// 首次启动 / 模式切换页面：选择「视频保护」或「播放还原」。
public struct LaunchModePicker: View {

    @Binding var selected: Bool        // true = protect, false = reveal; dismissed when set
    @Environment(\.dismiss) private var dismiss

    public init(selected: Binding<Bool>) {
        _selected = selected
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 32) {
                Text("PixelVeil")
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)

                Text("像素分块置乱")
                    .font(.system(size: 18, design: .serif))
                    .foregroundStyle(.gray)

                Spacer().frame(height: 40)

                Button(action: {
                    AppSettings.save(.protect)
                    selected = false
                    dismiss()
                }) {
                    Label("视频保护", systemImage: "lock.shield")
                        .font(.title2)
                        .fontWeight(.medium)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(20)
                        .background(Color.blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
                }

                Button(action: {
                    AppSettings.save(.reveal)
                    selected = false
                    dismiss()
                }) {
                    Label("播放还原", systemImage: "play.rectangle.fill")
                        .font(.title2)
                        .fontWeight(.medium)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(20)
                        .background(Color.green.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
                }

                Spacer()
            }
            .padding()
        }
    }
}
