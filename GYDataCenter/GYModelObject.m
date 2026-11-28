//
//  GYModelObject.m
//  GYDataCenter
//
//  Created by 佘泽坡 on 6/24/16.
//  Copyright © 2016 佘泽坡. All rights reserved.
//

#import "GYModelObject.h"

#import "GYDataContext.h"
#import "GYDCUtilities.h"
#import "GYReflection.h"
#import <objc/runtime.h>

// Storage for relationship values, shared by the dynamic accessors and
// -copyWithZone:. Declared before both so it is visible throughout the file.
static const void * const kRelationshipValuesKey = &kRelationshipValuesKey;

@implementation GYModelObject

@synthesize cacheHit = _cacheHit;
@synthesize fault = _fault;
@synthesize saving = _saving;
@synthesize deleted = _deleted;

+ (instancetype)objectWithDictionary:(NSDictionary *)dictionary {
    GYModelObject *object = [[self alloc] init];
    
    NSArray *persistentProperties = [self persistentProperties];
    NSDictionary *propertyTypes = [self propertyTypes];
    for (NSString *key in dictionary.allKeys) {
        if ([persistentProperties containsObject:key]) {
            id value = [dictionary objectForKey:key];
            GYPropertyType propertyType = [[propertyTypes objectForKey:key] unsignedIntegerValue];
            if (propertyType == GYPropertyTypeRelationship) {
                NSAssert([value isKindOfClass:[NSDictionary class]], @"");
                Class propertyClass = [[self propertyClasses] objectForKey:key];
                value = [propertyClass objectWithDictionary:value];
            }
            [object setValue:value forKey:key];
        }
    }
    
    return object;
}

#pragma mark - NSCopying

- (id)copyWithZone:(NSZone *)zone {
    Class modelClass = [self class];
    GYModelObject *object = [[modelClass alloc] init];

    static NSSet *transientProperties;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // State that belongs to this particular instance, not to its values.
        transientProperties = [NSSet setWithObjects:@"cacheHit", @"saving", @"deleted", nil];
    });

    NSSet *relationshipProperties = [modelClass relationshipProperties];
    NSMutableSet *copiedProperties = [[NSMutableSet alloc] init];
    for (Class currentClass = modelClass;
         currentClass && currentClass != [GYModelObject class];
         currentClass = class_getSuperclass(currentClass)) {
        unsigned int propertyCount = 0;
        objc_property_t *properties = class_copyPropertyList(currentClass, &propertyCount);
        for (unsigned int i = 0; i < propertyCount; ++i) {
            NSString *property = [NSString stringWithUTF8String:property_getName(properties[i])];
            if (!property.length ||
                [copiedProperties containsObject:property] ||
                [transientProperties containsObject:property]) {
                continue;
            }
            [copiedProperties addObject:property];

            if ([relationshipProperties containsObject:property]) {
                // Relationships are copied as raw stored values below. Going
                // through the accessor here would realize every fault and issue
                // one query per relationship.
                continue;
            }

            const char *attributes = property_getAttributes(properties[i]);
            NSArray *attributeComponents = attributes ? [@(attributes) componentsSeparatedByString:@","] : nil;
            if ([attributeComponents containsObject:@"R"]) {
                // A readonly property with a synthesized ivar is still writable
                // through KVC (it writes the ivar directly), and immutable
                // models commonly expose readonly properties. Only a computed
                // property, which has no storage, must be skipped.
                NSString *underscoreName = [@"_" stringByAppendingString:property];
                if (!class_getInstanceVariable(currentClass, underscoreName.UTF8String) &&
                    !class_getInstanceVariable(currentClass, property.UTF8String)) {
                    continue;
                }
            }
            [object setValue:[self valueForKey:property] forKey:property];
        }
        free(properties);
    }

    @synchronized (self) {
        NSMutableDictionary *relationshipValues = objc_getAssociatedObject(self, kRelationshipValuesKey);
        if (relationshipValues) {
            objc_setAssociatedObject(object, kRelationshipValuesKey,
                                     [relationshipValues mutableCopy], OBJC_ASSOCIATION_RETAIN);
        }
    }

    // A copy of a fault is still a fault: it does not know the columns it never
    // loaded, so saving it would overwrite them with NULL.
    if (self.isFault) {
        [(id)object setValue:@YES forKey:@"fault"];
    }

    return object;
}

#pragma mark - GYModelObjectProtocol

+ (NSString *)dbName {
    NSAssert(NO, @"Should use method of a subclass.");
    return nil;
}

+ (NSString *)tableName {
    NSAssert(NO, @"Should use method of a subclass.");
    return nil;
}

+ (NSString *)primaryKey {
    return nil;
}

+ (NSArray *)persistentProperties {
    NSAssert(NO, @"Should use method of a subclass.");
    return nil;
}

+ (NSDictionary *)propertyTypes {
    static const void * const kPropertyTypesKey = &kPropertyTypesKey;
    NSDictionary *result = objc_getAssociatedObject(self, kPropertyTypesKey);
    if (!result) {
        NSArray *properties = [GYDCUtilities persistentPropertiesForClass:self];
        result = [[NSMutableDictionary alloc] initWithCapacity:properties.count];
        for (NSString *property in properties) {
            GYPropertyType type = [GYDCUtilities propertyTypeOfClass:self propertyName:property];
            if (type == GYPropertyTypeUndefined) {
                // Fail loudly in development instead of building a table column
                // (or a KVC access) for a property that does not exist. A real
                // NSCoding class is GYPropertyTypeObject and is not caught here.
                NSLog(@"DB Error: '%@' of class %@ is not a valid persistent property. Check that it exists and has a supported type.",
                      property, NSStringFromClass(self));
                NSAssert(NO, @"Invalid persistent property '%@' of class %@", property, NSStringFromClass(self));
            }
            [(NSMutableDictionary *)result setObject:@(type) forKey:property];
        }
        objc_setAssociatedObject(self, kPropertyTypesKey, result, OBJC_ASSOCIATION_COPY);
    }
    return result;
}

+ (NSDictionary *)propertyClasses {
    static const void * const kPropertyClassesKey = &kPropertyClassesKey;
    NSDictionary *result = objc_getAssociatedObject(self, kPropertyClassesKey);
    if (!result) {
        result = [[NSMutableDictionary alloc] init];
        NSDictionary *propertyTypes = [self propertyTypes];
        for (NSString *property in propertyTypes.allKeys) {
            GYPropertyType type = [[propertyTypes objectForKey:property] unsignedIntegerValue];
            if (type == GYPropertyTypeRelationship ||
                type == GYPropertyTypeTransformable) {
                NSString *className = [GYReflection propertyTypeOfClass:self propertyName:property];
                Class propertyClass = NSClassFromString(className);
                [(NSMutableDictionary *)result setObject:propertyClass forKey:property];
            }
        }
        objc_setAssociatedObject(self, kPropertyClassesKey, result, OBJC_ASSOCIATION_COPY);
    }
    return result;
}

+ (NSSet *)relationshipProperties {
    static const void * const kRelationshipPropertiesKey = &kRelationshipPropertiesKey;
    NSSet *result = objc_getAssociatedObject(self, kRelationshipPropertiesKey);
    if (!result) {
        result = [[NSMutableSet alloc] init];
        NSDictionary *propertyTypes = [self propertyTypes];
        for (NSString *property in propertyTypes.allKeys) {
            GYPropertyType type = [[propertyTypes objectForKey:property] unsignedIntegerValue];
            if (type == GYPropertyTypeRelationship) {
                [(NSMutableSet *)result addObject:property];
            }
        }
        objc_setAssociatedObject(self, kRelationshipPropertiesKey, result, OBJC_ASSOCIATION_COPY);
    }
    return result;
}

+ (GYCacheLevel)cacheLevel {
    return GYCacheLevelDefault;
}

+ (NSString *)fts {
    return nil;
}

#pragma mark - Dynamic Accessers

+ (BOOL)resolveInstanceMethod:(SEL)aSEL {
    Class class = [self class];
    if ([[self relationshipGetterNames] containsObject:NSStringFromSelector(aSEL)]) {
        SEL getterSelector = @selector(dynamicRelationshipGetter);
        Method getterMethod = class_getInstanceMethod(class, getterSelector);
        class_addMethod(class,
                        aSEL,
                        method_getImplementation(getterMethod),
                        method_getTypeEncoding(getterMethod));
        return YES;
    }
    if ([[self relationshipSetterNames] objectForKey:NSStringFromSelector(aSEL)]) {
        SEL setterSelector = @selector(dynamicRelationshipSetter:);
        Method setterMethod = class_getInstanceMethod(class, setterSelector);
        class_addMethod(class,
                        aSEL,
                        method_getImplementation(setterMethod),
                        method_getTypeEncoding(setterMethod));
        return YES;
    }
    return [super resolveInstanceMethod:aSEL];
}

- (void)storeRelationshipValue:(id)value forProperty:(NSString *)property {
    if (!property) {
        return;
    }
    @synchronized (self) {
        NSMutableDictionary *relationshipValues = objc_getAssociatedObject(self, kRelationshipValuesKey);
        if (!relationshipValues) {
            relationshipValues = [[NSMutableDictionary alloc] init];
            objc_setAssociatedObject(self, kRelationshipValuesKey, relationshipValues, OBJC_ASSOCIATION_RETAIN);
        }
        if (value) {
            [relationshipValues setObject:value forKey:property];
        } else {
            [relationshipValues removeObjectForKey:property];
        }
    }
}

- (GYModelObject *)dynamicRelationshipGetter {
    NSString *property = NSStringFromSelector(_cmd);
    id value = nil;
    @synchronized (self) {
        value = [objc_getAssociatedObject(self, kRelationshipValuesKey) objectForKey:property];
    }

    if ([value isKindOfClass:[GYModelObject class]]) {
        GYModelObject *modelObject = value;
        if (!modelObject.isFault) {
            return modelObject;
        }
        // A fault only knows the primary key; resolve it to the full row. The
        // query runs outside the lock: holding it across database I/O would let
        // a getter and a loader of another instance deadlock on each other.
        Class modelClass = [modelObject class];
        GYModelObject *result = [modelClass objectForId:[modelObject valueForKey:[modelClass primaryKey]]];
        if (result) {
            [self storeRelationshipValue:result forProperty:property];
        }
        return result;
    }

    if (value) {
        // The value was stored as a raw primary key (for example when the row
        // was read from the database) instead of a model instance.
        Class propertyClass = [[[self class] propertyClasses] objectForKey:property];
        if (!propertyClass || ![propertyClass isSubclassOfClass:[GYModelObject class]]) {
            NSLog(@"DB Error: Cannot resolve relationship '%@' of class %@ to a model class.",
                  property, NSStringFromClass([self class]));
            return nil;
        }
        GYModelObject *result = [propertyClass objectForId:value];
        if (result) {
            [self storeRelationshipValue:result forProperty:property];
        }
        return result;
    }

    return nil;
}

- (void)dynamicRelationshipSetter:(id)value {
    // The value may be a raw primary key while loading a row, so do not require
    // it to be a GYModelObject here.
    NSString *property = [[[self class] relationshipSetterNames] objectForKey:NSStringFromSelector(_cmd)];
    [self storeRelationshipValue:value forProperty:property];
}

+ (NSSet *)relationshipGetterNames {
    static const void * const kRelationshipGetterNamesKey = &kRelationshipGetterNamesKey;
    NSSet *result = objc_getAssociatedObject(self, kRelationshipGetterNamesKey);
    if (!result) {
        result = [[NSMutableSet alloc] init];
        NSDictionary *propertyTypes = [self propertyTypes];
        for (NSString *property in propertyTypes.allKeys) {
            GYPropertyType type = [[propertyTypes objectForKey:property] unsignedIntegerValue];
            if (type == GYPropertyTypeRelationship) {
                [(NSMutableSet *)result addObject:property];
            }
        }
        objc_setAssociatedObject(self, kRelationshipGetterNamesKey, result, OBJC_ASSOCIATION_COPY);
    }
    return result;
}

+ (NSDictionary *)relationshipSetterNames {
    static const void * const kRelationshipSetterNamesKey = &kRelationshipSetterNamesKey;
    NSDictionary *result = objc_getAssociatedObject(self, kRelationshipSetterNamesKey);
    if (!result) {
        result = [[NSMutableDictionary alloc] init];
        NSDictionary *propertyTypes = [self propertyTypes];
        for (NSString *property in propertyTypes.allKeys) {
            GYPropertyType type = [[propertyTypes objectForKey:property] unsignedIntegerValue];
            if (type == GYPropertyTypeRelationship) {
                NSString *setterName = [NSString stringWithFormat:@"set%@%@:",
                                        [[property substringToIndex:1] uppercaseString],
                                        [property substringFromIndex:1]];
                [(NSMutableDictionary *)result setObject:property forKey:setterName];
                
            }
        }
        objc_setAssociatedObject(self, kRelationshipSetterNamesKey, result, OBJC_ASSOCIATION_COPY);
    }
    return result;
}

#pragma mark - Data Manipulation

+ (instancetype)objectForId:(id)primaryKey {
    return [[GYDataContext sharedInstance] getObject:self properties:nil primaryKey:primaryKey];
}

+ (NSArray *)objectsWhere:(NSString *)where arguments:(NSArray *)arguments {
    return [[GYDataContext sharedInstance] getObjects:self properties:nil where:where arguments:arguments];
}

+ (NSArray *)idsWhere:(NSString *)where arguments:(NSArray *)arguments {
    return [[GYDataContext sharedInstance] getIds:self where:where arguments:arguments];
}

+ (NSNumber *)aggregate:(NSString *)function where:(NSString *)where arguments:(NSArray *)arguments {
    return [[GYDataContext sharedInstance] aggregate:self function:function where:where arguments:arguments];
}

- (void)save {
    [[GYDataContext sharedInstance] saveObject:self];
}

- (void)deleteObject {
    Class<GYModelObjectProtocol> modelClass = [self class];
    [[GYDataContext sharedInstance] deleteObject:modelClass primaryKey:[self valueForKey:[modelClass primaryKey]]];
}

+ (void)deleteObjectsWhere:(NSString *)where arguments:(NSArray *)arguments {
    [[GYDataContext sharedInstance] deleteObjects:self where:where arguments:arguments];
}

- (instancetype)updateObjectSet:(NSDictionary *)set {
    Class<GYModelObjectProtocol> modelClass = [self class];
    return [[GYDataContext sharedInstance] updateAndReturnObject:modelClass set:set primaryKey:[self valueForKey:[modelClass primaryKey]]];
}

+ (void)updateObjectsSet:(NSDictionary *)set where:(NSString *)where arguments:(NSArray *)arguments {
    [[GYDataContext sharedInstance] updateObjects:self set:set where:where arguments:arguments];
}

@end
