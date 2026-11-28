#import <Foundation/Foundation.h>

static void require(BOOL condition, NSString *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message.UTF8String);
        exit(1);
    }
}
static NSDictionary *plist(NSString *path) {
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
    require(data != nil, [NSString stringWithFormat:@"read %@: %@", path, error]);
    id value = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&error];
    require([value isKindOfClass:NSDictionary.class], [NSString stringWithFormat:@"parse %@: %@", path, error]);
    return value;
}
int main(void) { @autoreleasepool {
    NSDictionary *info = plist(@"ShareExtension/Resources/Info.plist");
    NSDictionary *extension = info[@"NSExtension"];
    require([extension[@"NSExtensionPointIdentifier"] isEqual:@"com.apple.share-services"], @"share extension point");
    require([extension[@"NSExtensionPrincipalClass"] isEqual:@"$(PRODUCT_MODULE_NAME).ShareViewController"], @"principal class");
    NSDictionary *rule = extension[@"NSExtensionAttributes"][@"NSExtensionActivationRule"];
    require([rule isKindOfClass:NSDictionary.class], @"bounded activation rule");
    for (NSString *key in @[@"NSExtensionActivationSupportsFileWithMaxCount", @"NSExtensionActivationSupportsImageWithMaxCount", @"NSExtensionActivationSupportsWebURLWithMaxCount"]) {
        require([rule[key] integerValue] == 8, key);
    }
    require([rule[@"NSExtensionActivationSupportsText"] boolValue], @"text activation");
    NSString *group = @"group.com.fluoxetine.luros";
    for (NSString *path in @[@"Packaging/LurosShare.entitlements", @"Packaging/Luros.entitlements"]) {
        require([plist(path)[@"com.apple.security.application-groups"] containsObject:group], path);
    }
    NSDictionary *permissions = plist(@"Packaging/LurosShare.entitlements");
    require([permissions[@"application-identifier"] isEqual:@"com.fluoxetine.luros.share"], @"extension identity");
    require(permissions.count == 2, @"extension has only identity and shared group entitlements");
    NSDictionary *project = plist(@"Luros.xcodeproj/project.pbxproj");
    NSDictionary *objects = project[@"objects"];
    NSDictionary *target = nil;
    NSString *targetID = nil;
    NSDictionary *app = nil;
    for (NSString *key in objects) {
        NSDictionary *object = objects[key];
        if ([object[@"isa"] isEqual:@"PBXNativeTarget"] && [object[@"name"] isEqual:@"LurosShare"]) { target = object; targetID = key; }
        if ([object[@"isa"] isEqual:@"PBXNativeTarget"] && [object[@"name"] isEqual:@"Luros"]) app = object;
    }
    require(target != nil && app != nil, @"app and share native targets");
    require([target[@"productType"] isEqual:@"com.apple.product-type.app-extension"], @"share product type");
    NSDictionary *configs = objects[target[@"buildConfigurationList"]];
    require([configs[@"buildConfigurations"] count] == 2, @"debug and release configurations");
    for (NSString *key in configs[@"buildConfigurations"]) {
        NSDictionary *settings = objects[key][@"buildSettings"];
        require([settings[@"PRODUCT_BUNDLE_IDENTIFIER"] isEqual:@"com.fluoxetine.luros.share"], @"share bundle ID");
        require([settings[@"CODE_SIGN_ENTITLEMENTS"] isEqual:@"Packaging/LurosShare.entitlements"], @"share signing entitlements");
        require([settings[@"INFOPLIST_FILE"] isEqual:@"ShareExtension/Resources/Info.plist"], @"share Info.plist");
        require([settings[@"APPLICATION_EXTENSION_API_ONLY"] isEqual:@"YES"], @"extension-safe APIs");
    }
    BOOL dependent = NO, embedded = NO, source = NO;
    for (NSString *key in app[@"dependencies"]) if ([objects[key][@"target"] isEqual:targetID]) dependent = YES;
    for (NSString *key in app[@"buildPhases"]) {
        NSDictionary *phase = objects[key];
        if (![phase[@"isa"] isEqual:@"PBXCopyFilesBuildPhase"] || [phase[@"dstSubfolderSpec"] integerValue] != 13) continue;
        for (NSString *buildID in phase[@"files"]) if ([objects[buildID][@"fileRef"] isEqual:target[@"productReference"]]) embedded = YES;
    }
    for (NSString *key in target[@"fileSystemSynchronizedGroups"]) if ([objects[key][@"path"] isEqual:@"ShareExtension"]) source = YES;
    require(dependent && embedded && source, @"host dependency, PlugIns embedding and source membership");
    puts("PASS: plist parsing, activation limits, shared permissions, Xcode target/configurations/dependency/embedding/source membership");
    return 0;
} }
