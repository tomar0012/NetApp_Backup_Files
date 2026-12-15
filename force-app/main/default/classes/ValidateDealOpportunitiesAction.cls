/**
 * Agent action: validates the collected deal JSON against Deal_Field_Config__mdt and live org data.
 */
public with sharing class ValidateDealOpportunitiesAction {
    public class Request {
        @InvocableVariable(
            required=true
            label='Deal Payload JSON'
            description='JSON: {"dealGroupId": optional existing DG id, "existingPrimaryOpportunity": optional name of an existing open opportunity, not in any Deal Group, that becomes the primary driver of the new Deal Group (then no new opportunity is primary and dealGroupId is not sent), "reviewedDuplicateIds": optional, "opportunities": [{"isPrimary": true|false, "reuseSharedFields": true|false, "fields": {fieldApiName: value}}]}. When dealGroupId is set, the primary flags are aligned to the group: its existing primary driver is kept and every new opportunity is non-primary, or, when the group has no primary driver, the first new opportunity becomes the primary driver. reuseSharedFields copies the first opportunity\'s shared (sync) values; any value in "fields" overrides it. reviewedDuplicateIds is the Flagged Duplicate Ids value from an earlier validation, sent only after the seller said those are different deals. Lookup values (account, contact) are the record names the seller gave (the account may also be given as its CMAT ID), never record Ids. Dates as YYYY-MM-DD.'
        )
        public String payloadJson;
    }

    public class Response {
        @InvocableVariable(label='Is Valid' description='True when every opportunity passed validation, no unreviewed potential duplicates remain, and the deal can be created after seller confirmation.')
        public Boolean isValid;

        @InvocableVariable(label='Errors' description='Problems with the entered values (missing or invalid fields, unknown account or contact) to fix with the seller, with valid options where available. Conflicts and duplicates are returned separately.')
        public String errors;

        @InvocableVariable(label='Warnings' description='Non-blocking notes to mention to the seller.')
        public String warnings;

        @InvocableVariable(label='Preview' description='Summary of the opportunities that will be created, with resolved values, the Deal Group and the primary driver. Show this to the seller before asking for confirmation.')
        public String preview;

        @InvocableVariable(label='Resolved Payload JSON' description='Validated payload with lookups resolved to record Ids and the final primary flags. Pass this unchanged to Create Deal Opportunities after the seller confirms.')
        public String resolvedPayloadJson;

        @InvocableVariable(label='Shared Field Summary' description='The first opportunity\'s shared (sync) field values. Show this before collecting the next opportunity and ask whether to reuse them.')
        public String sharedFieldSummary;

        @InvocableVariable(label='Per-Opportunity Fields' description='Fields that are not synced and must be asked for every opportunity.')
        public String perOpportunityFields;

        @InvocableVariable(label='Primary Assigned To New' description='True when the joined Deal Group has no primary driver, so the first new opportunity becomes its primary driver. Say this in the preview.')
        public Boolean primaryAssignedToNew;

        @InvocableVariable(label='Has Potential Duplicates' description='True when existing open opportunities look like the same customer deal. Explain why and ask the seller how to proceed before creating anything.')
        public Boolean hasPotentialDuplicates;

        @InvocableVariable(label='Potential Duplicates' description='Existing opportunities that may be the same customer deal, each with the reasons it was flagged (same DP account and close date within 60 days, plus the same primary contact or similar deal context) as clickable links.')
        public String potentialDuplicates;

        @InvocableVariable(label='Has Conflicts' description='True when the deal breaks a Deal Group rule: the Deal Group does not exist, is inactive (it has a Closed Won opportunity), has more than one primary driver, or belongs to a different account, or the existing primary driver cannot be used. Opportunities of other owners and Closed Lost opportunities in the group are NOT conflicts. Conflicts can never be overridden: nothing can be created until the seller changes the plan.')
        public Boolean hasConflicts;

        @InvocableVariable(label='Conflicts' description='Each conflict with the reason, one per line. Show these under "Conflict".')
        public String conflicts;

        @InvocableVariable(label='Flagged Duplicate Ids' description='Record Ids of the flagged existing opportunities. When the seller says they are different deals, send this value unchanged as reviewedDuplicateIds in the next payload.')
        public String flaggedDuplicateIds;
    }

    @InvocableMethod(
        label='Validate Deal Opportunities'
        description='Validates all collected opportunity values (required fields, picklist values, dates, numbers, account and contact lookups, the Deal Group and its primary driver) and returns errors, conflicts, duplicates or a creation preview plus the shared values available for reuse.'
    )
    public static List<Response> validate(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            DealOpportunityService.ValidationResult vr = DealOpportunityService.validate(req.payloadJson);
            Response res = new Response();
            res.isValid = vr.isValid;
            res.errors = DealOpportunityService.issuesToText(vr.fieldIssues());
            res.warnings = DealOpportunityService.issuesToText(vr.warnings);
            res.perOpportunityFields = vr.perOpportunityFieldLabels();
            res.primaryAssignedToNew = vr.primaryAssignedToNew;
            res.hasConflicts = vr.hasConflicts();
            res.conflicts = DealOpportunityService.issuesToText(vr.conflictIssues());
            res.hasPotentialDuplicates = !vr.duplicates.isEmpty();
            res.potentialDuplicates = vr.duplicatesText();
            if (res.hasPotentialDuplicates) {
                // Duplicates need the seller's review before anything can be previewed or created; conflicts block on their own.
                res.isValid = false;
                res.flaggedDuplicateIds = vr.duplicateIdsText();
            } else if (vr.isValid) {
                res.preview = vr.previewText();
                res.resolvedPayloadJson = vr.resolvedPayloadJson();
                res.sharedFieldSummary = vr.sharedSummaryText();
            }
            responses.add(res);
        }
        return responses;
    }
}