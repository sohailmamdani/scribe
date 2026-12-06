// Used by create-invitation.py. Reads the private setup URL on stdin and returns
// PNG data; never invoke this with a credential in a command-line argument.
import AppKit
import CoreImage
let data = FileHandle.standardInput.readDataToEndOfFile()
let filter = CIFilter(name: "CIQRCodeGenerator")!
filter.setValue(data, forKey: "inputMessage")
filter.setValue("M", forKey: "inputCorrectionLevel")
let image = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 7, y: 7))
let cg = CIContext().createCGImage(image, from: image.extent)!
let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
FileHandle.standardOutput.write(png)
