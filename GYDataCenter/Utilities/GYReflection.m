//
//  GYReflection.m
//  GYDBRunner
//
//  Created by Zepo She on 12/29/14.
//  Copyright (c) 2014 Tencent. All rights reserved.
//

#import "GYReflection.h"

#import <objc/runtime.h>

@implementation GYReflection

+ (NSString *)propertyTypeOfClass:(Class)classType propertyName:(NSString *)propertyName {
    // Cache by the class object itself, not by NSStringFromClass: two classes
    // with the same name loaded from different images must not share entries.
    static const void * const kPropertyTypeMapKey = &kPropertyTypeMapKey;
    @synchronized([GYReflection class]) {
        NSMutableDictionary *propertyTypeMap = objc_getAssociatedObject(classType, kPropertyTypeMapKey);
        if (!propertyTypeMap) {
            propertyTypeMap = [[NSMutableDictionary alloc] init];
            objc_setAssociatedObject(classType, kPropertyTypeMapKey, propertyTypeMap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        NSString *type = [propertyTypeMap objectForKey:propertyName];
        if (!type) {
            objc_property_t property = class_getProperty(classType, [propertyName UTF8String]);
            if (!property) {
                // The property does not exist on the class (typo or renamed).
                // property_getAttributes(NULL) has undefined behavior.
                NSLog(@"DB Error: Class %@ has no property named '%@'. Check +persistentProperties.",
                      NSStringFromClass(classType), propertyName);
                return nil;
            }
            const char *attributesCString = property_getAttributes(property);
            if (!attributesCString) {
                NSLog(@"DB Error: Cannot read the attributes of property '%@' of class %@.",
                      propertyName, NSStringFromClass(classType));
                return nil;
            }
            NSString *attributes = [NSString stringWithCString:attributesCString encoding:NSUTF8StringEncoding];
            if (!attributes) {
                NSLog(@"DB Error: Cannot decode the attributes of property '%@' of class %@.",
                      propertyName, NSStringFromClass(classType));
                return nil;
            }

            if ([attributes hasPrefix:@"T@"]) {
                NSArray *substrings = [attributes componentsSeparatedByString:@"\""];
                if ([substrings count] >= 2) {
                    type = [substrings objectAtIndex:1];
                } else {
                    type = @"id";
                }
            } else if ([attributes hasPrefix:@"T{"]) {
                type = @"struct";
            } else {
                if ([attributes hasPrefix:@"Ti"]) {
                    type = @"int";
                } else if ([attributes hasPrefix:@"TI"]) {
                    type = @"unsigned";
                } else if ([attributes hasPrefix:@"Ts"]) {
                    type = @"short";
                } else if ([attributes hasPrefix:@"Tl"]) {
                    type = @"long";
                } else if ([attributes hasPrefix:@"TL"]) {
                    type = @"unsigned long";
                } else if ([attributes hasPrefix:@"Tq"]) {
                    type = @"long long";
                } else if ([attributes hasPrefix:@"TQ"]) {
                    type = @"unsigned long long";
                } else if ([attributes hasPrefix:@"TB"]) {
                    type = @"bool";
                } else if ([attributes hasPrefix:@"Tf"]) {
                    type = @"float";
                } else if ([attributes hasPrefix:@"Td"]) {
                    type = @"double";
                } else if ([attributes hasPrefix:@"Tc"]) {
                    type = @"char";
                } else if ([attributes hasPrefix:@"T^i"]) {
                    type = @"int *";
                } else if ([attributes hasPrefix:@"T^I"]) {
                    type = @"unsigned *";
                } else if ([attributes hasPrefix:@"T^s"]) {
                    type = @"short *";
                } else if ([attributes hasPrefix:@"T^l"]) {
                    type = @"long *";
                } else if ([attributes hasPrefix:@"T^q"]) {
                    type = @"long long *";
                } else if ([attributes hasPrefix:@"T^Q"]) {
                    type = @"unsigned long long *";
                } else if ([attributes hasPrefix:@"T^B"]) {
                    type = @"bool *";
                } else if ([attributes hasPrefix:@"T^f"]) {
                    type = @"float *";
                } else if ([attributes hasPrefix:@"T^d"]) {
                    type = @"double *";
                } else if ([attributes hasPrefix:@"T*"]) {
                    type = @"char *";
                } else {
                    // Leave type nil. Inserting nil into the cache would throw,
                    // and reporting an unknown type is more useful than crashing.
                    NSLog(@"DB Error: Unsupported type encoding '%@' for property '%@' of class %@.",
                          attributes, propertyName, NSStringFromClass(classType));
                }
            }
            if (type) {
                [propertyTypeMap setObject:type forKey:propertyName];
            }
        }

        return type;
    }
}

@end
