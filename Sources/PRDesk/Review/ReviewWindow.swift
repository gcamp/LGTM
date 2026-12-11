import SwiftUI

// Owned by the review work stream.
struct ReviewWindow: View {
    let target: ReviewTarget?
    var body: some View { Text(String(describing: target)) }
}
