import Foundation
import ImageIO
import CryptoKit

@main struct VisionInputProbe {
  static func refused(_ action: () throws -> Void) {
    do { try action(); fatalError("Unsafe vision snapshot accepted") } catch { }
  }
  static func main() throws {
    let fm=FileManager.default
    let root=URL(fileURLWithPath:CommandLine.arguments[3],isDirectory:true)
    try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    for (index,name) in [(1,"page"),(2,"excerpt")] {
      let url=URL(fileURLWithPath:CommandLine.arguments[index])
      let input=try Data(contentsOf:url)
      let bytes=try PersonalAttachment.visionSnapshot(url)
      let image=CGImageSourceCreateWithData(bytes as CFData,nil)!
      let properties=CGImageSourceCopyPropertiesAtIndex(image,0,nil)! as NSDictionary
      precondition(bytes.count<=640*1024 && CGImageSourceGetType(image)! as String=="public.png")
      precondition(properties[kCGImagePropertyExifDictionary]==nil && properties[kCGImagePropertyGPSDictionary]==nil)
      precondition(bytes.range(of:Data("iTXt".utf8))==nil && bytes.range(of:Data("eXIf".utf8))==nil)
      let path=root.appendingPathComponent(name+".png")
      try bytes.write(to:path,options:.withoutOverwriting)
      let after=try Data(contentsOf:url)
      precondition(after==input)
      print("VISION_SNAPSHOT",name,bytes.count,"metadata=false originalUnchanged=true")
    }
    let fake=root.appendingPathComponent("wrong.jpg")
    try Data("wrong input".utf8).write(to:fake)
    refused{_=try PersonalAttachment.visionSnapshot(fake)}
    try fm.removeItem(at:fake)
    try fm.createSymbolicLink(at:fake,withDestinationURL:URL(fileURLWithPath:CommandLine.arguments[1]))
    refused{_=try PersonalAttachment.visionSnapshot(fake)}
    try fm.removeItem(at:fake)
    try fm.copyItem(at:root.appendingPathComponent("page.png"),to:fake)
    refused{_=try PersonalAttachment.visionSnapshot(fake)}
    try fm.removeItem(at:fake)
    print("VISION_SELECTED wrongTypeDenied=true invalidDenied=true linkedDenied=true")
  }
}
