/**
 * SPDX-FileCopyrightText: 2020 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Realm/Realm.h>

#import "TalkAccount.h"
#import "NCTypes.h"

extern NSInteger const kChatMessageGroupTimeDifference;

extern NSString * const kMessageTypeComment;
extern NSString * const kMessageTypeCommentDeleted;
extern NSString * const kMessageTypeSystem;
extern NSString * const kMessageTypeCommand;
extern NSString * const kMessageTypeVoiceMessage;

extern NSString * const kSharedItemTypeAudio;
extern NSString * const kSharedItemTypeDeckcard;
extern NSString * const kSharedItemTypeFile;
extern NSString * const kSharedItemTypeLink;
extern NSString * const kSharedItemTypeLocation;
extern NSString * const kSharedItemTypeMedia;
extern NSString * const kSharedItemTypeOther;
extern NSString * const kSharedItemTypeVoice;
extern NSString * const kSharedItemTypePoll;
extern NSString * const kSharedItemTypeRecording;
extern NSString * const kSharedItemTypePinned;


@class NCChatMessage;
@class NCRoom;
@class NCChatReaction;
@class NCMessageFileParameter;
@class NCMessageLocationParameter;
@class NCDeckCardParameter;

typedef void (^GetReferenceDataCompletionBlock)(NCChatMessage *message, NSDictionary *referenceData, NSString *url);

@interface NCChatMessage : RLMObject <NSCopying>

@property (nonatomic, strong, nullable) NSString *internalId; // accountId@token@messageId
@property (nonatomic, strong, nullable) NSString *accountId;
@property (nonatomic, strong) NSString *actorDisplayName;
@property (nonatomic, strong) NSString *actorId;
@property (nonatomic, strong) NSString *actorType;
@property (nonatomic, assign) NSInteger messageId;
@property (nonatomic, strong) NSString *message;
@property (nonatomic, strong, nullable) NSString *messageParametersJSONString;
@property (nonatomic, assign) NSInteger timestamp;
@property (nonatomic, strong) NSString *token;
@property (nonatomic, strong) NSString *systemMessage;
@property (nonatomic, assign) BOOL isReplyable;
@property (nonatomic, strong) NSString *parentId;
@property (nonatomic, strong) NSString *referenceId;
@property (nonatomic, strong) NSString *messageType;
@property (nonatomic, strong) NSString *reactionsJSONString;
@property (nonatomic, strong) NSString *reactionsSelfJSONString;
@property (nonatomic, assign) NSInteger expirationTimestamp;
@property (nonatomic, assign) BOOL isTemporary;
@property (nonatomic, assign) BOOL sendingFailed;
@property (nonatomic, assign) BOOL isGroupMessage;
@property (nonatomic, assign) BOOL isDeleting;
@property (nonatomic, assign) BOOL isSilent;
@property (nonatomic, assign) BOOL isOfflineMessage;
@property (nonatomic, assign) NSInteger offlineMessageRetryCount;
@property (nonatomic, strong) RLMArray<RLMInt> *collapsedMessages;
@property (nonatomic, strong, nullable) NCChatMessage *collapsedBy;
@property (nonatomic, strong) NSString *collapsedMessage;
@property (nonatomic, strong) NSString *collapsedMessageParametersJSONString;
@property (nonatomic, assign) BOOL collapsedIncludesActorSelf;
@property (nonatomic, assign) BOOL collapsedIncludesUserSelf;
@property (nonatomic, assign) BOOL isCollapsed;
@property (nonatomic, assign) BOOL isMarkdownMessage;
@property (nonatomic, strong, nullable) NSString *lastEditActorType;
@property (nonatomic, strong, nullable) NSString *lastEditActorId;
@property (nonatomic, strong, nullable) NSString *lastEditActorDisplayName;
@property (nonatomic, assign) NSInteger lastEditTimestamp;
@property (nonatomic, assign) NSInteger threadId;
@property (nonatomic, assign) BOOL isThread;
@property (nonatomic, strong, nullable) NSString *threadTitle;
@property (nonatomic, assign) NSInteger threadReplies;
@property (nonatomic, strong, nullable) NSString *pinnedActorType;
@property (nonatomic, strong, nullable) NSString *pinnedActorId;
@property (nonatomic, strong, nullable) NSString *pinnedActorDisplayName;
@property (nonatomic, assign) NSInteger pinnedUntil;
@property (nonatomic, assign) NSInteger pinnedAt;
@property (nonatomic, assign) NSInteger replyToMessageId;
@property (nonatomic, strong, nullable) NSString *replyToConversationToken;
@property (nonatomic, strong, nullable) NSString *replyToConversationName;
@property (nonatomic, strong, nullable) NSString *replyToActorDisplayName;

+ (instancetype)messageWithDictionary:(NSDictionary *)messageDict;
+ (instancetype)messageWithDictionary:(NSDictionary *)messageDict andAccountId:(NSString *)accountId;

- (NCMessageFileParameter *)file;
- (NCMessageLocationParameter * _Nullable)geoLocation;
- (NCDeckCardParameter * _Nullable)deckCard;
- (NSString *)objectShareLink;
- (NSMutableAttributedString *)parsedMessage;
- (NSMutableAttributedString *)parsedMarkdown;
- (NSMutableAttributedString *)parsedMarkdownForChat;
- (BOOL)containsURL;
- (void)getReferenceDataWithCompletionBlock:(GetReferenceDataCompletionBlock _Nullable)block;
- (void)setPreviewImageSize:(CGSize)size;
- (NSString *)threadTitle;

// Public for swift extension
- (NSMutableArray * _Nonnull)temporaryReactions;

@end
