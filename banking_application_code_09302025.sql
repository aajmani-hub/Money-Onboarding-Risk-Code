WITH start_date AS
         (Select distinct calendar_date
          from TDM_RISK_MGMT_HUB.summarized.rr_dates

--where year>=2021
          where year <= 2025
            and calendar_date >= current_date - 400
            and calendar_date <= current_date),


     closed_accounts as
         (select *
          from (select distinct ba.business_account_id
                              , account_open_date
                              , account_closed_date
                              , account_closed_reason
                              , ba.account_restricted_ind
                              , account_restricted_reason
                              , account_status
                              , BA.USER_ID                                                              as closed_uid
                              , case when cn.customer_number is not null then 1 else 0 end              as fraud_restricted_ind
                              , case
                                    when account_closed_date is not null and
                                         (account_closed_reason = 'Closed by SoFi - Charge-Off / Write-Off' OR
                                          account_closed_reason = 'Closed by SoFi - Failed KYC' OR
                                          account_closed_reason = 'Closed by SoFi - Risk Request'
                                             )
                                        then 1
                                    else 0 end                                                          as fraud_closed_ind
                              , rank() over (partition by b.USER_ID order by b.REPORTING_DATE_ID desc ) as OrderNum --Changed from banking_account_id
                FROM TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_ACCOUNT_DAILY_FACTS b
                         left join TDM_RISK_MGMT_HUB.summarized.RR_BANKING_ACCOUNTS ba
                                   on b.banking_account_id = ba.banking_account_id
                         left join
                     (select distinct customer_number
                      from TDM_BANK.MODELED.profile_customer_restrictions
                      where restriction_flag in ('150', '21', '30', '50', '71')) cn
                     on cn.customer_number = ba.customer_number
                Where account_open_date in (select * from start_date)
                  and product_type in ('SoFi Money Cash Account', 'SoFi Bank DDA', 'SOFI BANK SAVINGS')
-- and business_account_number between 410000000000 and 420000000000
               ) abc
          where OrderNum = 1),

     closed_accounts_06242022 as
         (Select b.user_id,
                 ba.business_account_id,
                 fact.lifetime_credits_amount,
                 abs(fact.lifetime_debits_amount) as lifetime_debits_amount,
                 fact.current_account_balance,
                 fact.prior_day_ending_balance,
                 fact.prior_30d_avg_account_balance,
                 ba.account_open_date,
                 ba.account_closed_date,
                 ba.account_closed_reason,
                 ba.account_restricted_ind,
                 ba.account_restricted_reason,
                 ba.account_status,
                 case
                     when ba.account_restricted_ind = 'true' and ba.account_closed_date is null
                         and ba.account_restricted_reason not like 'Customer Initiated Freeze' then 1
                     else 0 end                   as fraud_restricted_ind
                  ,
                 case
                     when ba.account_closed_date is not null and
                          (ba.account_closed_reason = 'Closed by SoFi - Charge-Off / Write-Off' OR
                           ba.account_closed_reason = 'Closed by SoFi - Failed KYC' OR
                           ba.account_closed_reason = 'Closed by SoFi - Risk Request'
                              )
                         then 1
                     else 0 end                   as fraud_closed_ind
          from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_ACCOUNT_DAILY_FACTS fact
                   left join TDM_RISK_MGMT_HUB.summarized.rr_dates d on fact.reporting_date_id = d.date_id
                   left join TDM_RISK_MGMT_HUB.summarized.RR_BANKING_ACCOUNTS ba
                             on fact.banking_account_id = ba.banking_account_id
                   left join TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BORROWERS b on fact.USER_ID = b.USER_ID
          Where ba.account_open_date in (select * from start_date)
            and d.calendar_date = date('2022-06-24')
            and ba.product_type in ('SoFi Money Cash Account', 'SoFi Bank DDA')
--             and ba.business_account_number between 410000000000 and 420000000000
         ),

     chargedoff_accounts AS
         (select distinct b.business_account_id,
                          sum(transaction_amount) as chargedoff_amt
          from TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_FACTS a
                   left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS b
                             on a.banking_account_id = b.banking_account_id
                   left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_DETAILS d2
                             on a.banking_transaction_details_id = d2.banking_transaction_details_id
          where transaction_code in ('DDCHGOFF', 'DDWRTOFF', 'SDCHGOFF', 'SDWRTOFF')
          group by 1),

     account_balance AS
         (Select bor.user_id,
                 Max(case
                         when ba.PRODUCT_TYPE_CODE in ('410', '411') then ba.business_account_id
                         else 0 end) as max_business_account_id,
                 sum(case
                         when fact.current_account_balance >= 0 then fact.current_account_balance
                         else 0 end) as positive_current_account_balance,
                 sum(case
                         when fact.current_account_balance < 0 then fact.current_account_balance
                         else 0 end) as negative_current_account_balance
          from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_ACCOUNT_DAILY_FACTS fact
                   left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba
                             on fact.banking_account_id = ba.banking_account_id
                   left join TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BORROWERS bor on fact.USER_ID = bor.USER_ID
                   left join TDM_RISK_MGMT_HUB.summarized.rr_dates d on fact.reporting_date_id = d.date_id
          Where ba.account_open_date in (select * from start_date)
            and ba.PRODUCT_TYPE_CODE in ('410', '411', '310', '340', '450')
            and ba.account_status = 'Active'
            and d.DATE_ID = (select max(x.reporting_date_id)
                             from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_ACCOUNT_DAILY_FACTS x) --changed
          group by 1),

     gross_dispute AS
         (select BUSINESS_account_id, sum(pc_amount) as gross_pc_amount, count(*) as dispute_transactions
          FROM (select distinct fact.borrower_id,
                                bor.User_ID,
                                ba.BUSINESS_account_id,
                                fact.reporting_date_id       as return_dayid,
                                abs(fact.transaction_amount) as pc_amount,
                                transaction_sequence         as returnSeq,
                                det.transaction_comment,
                                det.transaction_code,
                                det.transaction_description,
                                det.return_code
                from TDM_RISK_MGMT_HUB.summarized.RR_BANKING_TRANSACTIONS_FACTS fact
                         left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba
                                   on fact.banking_account_id = ba.banking_account_id
                         LEFT JOIN TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BORROWERS bor on fact.USER_ID = bor.USER_ID
                         LEFT JOIN TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_DETAILS det
                                   on det.banking_transaction_details_id = fact.banking_transaction_details_id
                where transaction_code in ('DDPC', 'DDFC')
                  and ba.ACCOUNT_OPEN_DATE in (select * from start_date)) abc
          group by 1),

     pos_spend AS
         (select BUSINESS_account_id, sum(pos_spend) as pos_spend_amount, count(*) as pos_spend_transactions
          FROM (select distinct fact.borrower_id,
                                bor.User_ID,
                                ba.BUSINESS_account_id,
                                fact.reporting_date_id       as return_dayid,
                                abs(fact.transaction_amount) as pos_spend,
                                transaction_sequence         as returnSeq,
                                det.transaction_comment,
                                det.transaction_code,
                                det.transaction_description,
                                det.return_code
                from TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_FACTS fact
                         left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba
                                   on fact.banking_account_id = ba.banking_account_id
                         LEFT JOIN TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BORROWERS bor on fact.USER_ID = bor.USER_ID
                         LEFT JOIN TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_DETAILS det
                                   on det.banking_transaction_details_id = fact.banking_transaction_details_id
                where transaction_code in ('POSDW')
                  and ba.ACCOUNT_OPEN_DATE in (select * from start_date)) abc
          group by 1),

     instant_funding AS
         (select BUSINESS_account_id, sum(transaction_amount) as if_amount, count(*) as if_transactions
          FROM (select distinct fact.borrower_id,
                                bor.User_ID,
                                ba.BUSINESS_account_id,
                                fact.reporting_date_id       as return_dayid,
                                abs(fact.transaction_amount) as transaction_amount,
                                transaction_sequence         as returnSeq,
                                det.transaction_comment,
                                det.transaction_code,
                                det.transaction_description,
                                det.return_code
                from TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_FACTS fact
                         left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba
                                   on fact.banking_account_id = ba.banking_account_id
                         LEFT JOIN TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BORROWERS bor on fact.USER_ID = bor.USER_ID
                         LEFT JOIN TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_DETAILS det
                                   on det.banking_transaction_details_id = fact.banking_transaction_details_id
                where transaction_code in ('DDIF', 'DSIF')
                  and ba.ACCOUNT_OPEN_DATE in (select * from start_date)) abc
          group by 1),

     direct_deposit AS
         (select User_id, sum(transaction_amount) as dd_amount, count(*) as dd_transactions
          FROM (select distinct fact.borrower_id,
                                bor.User_ID,
                                ba.BUSINESS_account_id,
                                fact.reporting_date_id       as return_dayid,
                                abs(fact.transaction_amount) as transaction_amount,
                                transaction_sequence         as returnSeq,
                                det.transaction_comment,
                                det.transaction_code,
                                det.transaction_description,
                                det.return_code
                from TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_FACTS fact
                         left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba
                                   on fact.banking_account_id = ba.banking_account_id
                         LEFT JOIN TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BORROWERS bor on fact.USER_ID = bor.USER_ID
                         LEFT JOIN TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_TRANSACTIONS_DETAILS det
                                   on det.banking_transaction_details_id = fact.banking_transaction_details_id
                where det.transaction_code in ('ACHINDD', 'ACHINSD')
                  and ba.ACCOUNT_OPEN_DATE in (select * from start_date)) abc
          group by 1),

     marketing_channel AS
         (select *
          from (select distinct cast(event_utc_adjust_timestamp as date)                                             as marketing_date,
                                BUSINESS_USER_ID                                                                     AS party_id,
                                CASE
                                    WHEN channel_grouping1 = 'Affiliate' THEN 'AFFILIATE'
                                    WHEN channel_grouping1 = 'Referral' THEN 'P2P/REFERRAL'
                                    WHEN final_channel = 'LCM_MHF' THEN 'MHF'
                                    WHEN channel_grouping1 = 'LCM' then 'LCM'
                                    WHEN channel_grouping1 IN ('Display', 'Paid Social', 'Online Video')
                                        THEN 'PAID DIGITAL'
                                    WHEN channel_grouping1 IN ('SEM') THEN 'SEM'
                                    WHEN channel_grouping1 = 'Organic' THEN 'SEO'
                                    WHEN 1 = 2 THEN 'EMPLOYER'
                                    WHEN channel_grouping1 = 'Direct' THEN 'DIRECT TO SOFI'
                                    WHEN channel_grouping1 = 'Organic' THEN 'ORGANIC'
                                    WHEN channel_grouping1 IN ('Direct Mail', 'Offline Media') THEN 'DIRECT TO SOFI'
                                    ELSE channel_grouping1
                                    END                                                                              AS last_touch_channel_group,
                                campaign,
                                regexp_like(SPLIT_PART(campaign, '_', 1), 'MONEY')                                   as money_campaign_ind,
                                regexp_like(SPLIT_PART(campaign, '_', 1), 'UNIVERSAL')                               as member_campaign_ind,
                                rank() over (partition by BUSINESS_USER_ID order by event_utc_adjust_timestamp asc ) as OrderNum
                FROM TDM_MARKETING.SUMMARIZED.MDS_MNY_MCAT_V1
                WHERE
--account_owner in ('SOFI MONEY','SAMSUNG') and
cast(event_utc_adjust_timestamp as date) in (select * from start_date)) abc
          where OrderNum = 1),

     ID_Theft as (select distinct customer_id as user_id_id_theft,
                                  1           as id_theft_ind
                  from tdm_money.CLEANSED.claims_claims_events
                  where category = 'THIRD_PARTY'
                    and STATUS = 'CONFIRMED'
                    and customer_id > 0),

     veriff_data AS
         (Select Party_id,
                 account_application_id,
                 validated_decision
          from (select *,
                       rank()
                               over (partition by party_id, account_application_id order by _dw_event_version_time desc ) as OrderNum
                from TDM_MONEY.CLEANSED.DOCUMENT_CAPTURE_RESULT
                where validated_decision in ('PASS', 'FAIL', 'ERROR')
                   --   and party_id = 25651941
               ) abc
          where OrderNum = 1),

     bankAcct_riskGrp as
         (select *
          from (SELECT
                    -- there are 2000+ customer in Nov-2018 without risk group assigned at first entry in the table, will pull separately
                    ba.customer_number,
                    b.USER_ID,
                    ba.business_account_id,
                    ba.customer_risk_group,
                    ba.account_type_desc,
                    ba.ACCOUNT_RESTRICTED_REASON,
                    rank() over (partition by b.USER_ID, ba.business_account_id
                        order by reporting_date_id asc ) as order_num
                FROM TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_ACCOUNT_DAILY_FACTS b
                         right join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba
                                    on b.banking_account_id = ba.banking_account_id
                WHERE account_open_date in (select * from start_date)
                  and ba.product_type in ('SoFi Money Cash Account', 'SoFi Bank DDA', 'SOFI BANK SAVINGS')
                   --and customer_risk_group in ('RG1','RG2','RG3','RG4','RG5')
               ) AA
          where order_num = 1),

     bankAcct_riskGrp_byAcct as
         (select *
          from (SELECT
                    -- there are 2000+ customer in Nov-2018 without risk group assigned at first entry in the table, will pull separately
                    ba.business_account_id,
                    ba.customer_risk_group,
                    B.USER_ID,
                    rank() over (partition by b.USER_ID, ba.business_account_id
                        order by reporting_date_id asc ) as order_num
                FROM TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_ACCOUNT_DAILY_FACTS b
                         right join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba
                                    on b.banking_account_id = ba.banking_account_id
                WHERE account_open_date in (select * from start_date)
                  and ba.product_type in ('SoFi Money Cash Account', 'SoFi Bank DDA', 'SOFI BANK SAVINGS')
                   --and customer_risk_group in ('RG1','RG2','RG3','RG4','RG5')
               ) AA
          where order_num = 1),


-- safe_data AS
-- (
--  select
--         sdh.response_risk_tier,
--         sdh.THREATMETRIX_POLICY_SCORE,
-- --         case when sd.sd_tmx_summary_reason_code like '%Device_Spoofing%' then 1 else 0 end as DeviceSpoofing,
-- --         case when sd.sd_tmx_summary_reason_code like '%GEO_Spoofing%' then 1 else 0 end as GEOSpoofing,
-- --         case when sd.phoneriskreasoncode like '%R601%' then 1 else 0 end as R601,
-- --         case when sd.phoneriskreasoncode like '%R604%' then 1 else 0 end as R604,
-- --         case when sd.phoneriskreasoncode like '%R605%' then 1 else 0 end as R605,
-- --         case when sd.phoneriskreasoncode like '%R606%' then 1 else 0 end as R606,
-- --         case when sd.phoneriskreasoncode like '%R608%' then 1 else 0 end as R608,
-- --         case when sd.phoneriskreasoncode like '%R617%' then 1 else 0 end as R617,
-- --         case when sd.phoneriskreasoncode like '%R622%' then 1 else 0 end as R622,
-- --         case when sd.phoneriskreasoncode like '%R623%' then 1 else 0 end as R623,
-- --         case when sd.phoneriskreasoncode like '%R642%' then 1 else 0 end as R642,
-- --         case when sd.phoneriskreasoncode like '%R646%' then 1 else 0 end as R646,
-- --         case when sd.fraudShieldIndicators like '%12%' then 1 else 0 end as FS12,
--         sd.*
--  from
-- (select
-- parse_json(document):meta:created_at::string as date,
-- parse_json(document):meta:params:strategy:requestingProd::string as product,
-- cast(parse_json(document):meta:params:appId as varchar) as appId,
-- --parse_json(document):meta:params:userId as userId,
-- parse_json(document):decision:overallFraud:score as overallFraud,
-- cast(parse_json(document):decision:fraudScoreCheck:score as varchar) as fraudScore,
--
-- cast(parse_json(document):decision:threatMetrixCheck:score as varchar) as threatMetrixScore,
-- cast(parse_json(document):decision:fraudShield12Check:score as varchar) as fraudShield12Score,
-- cast(parse_json(document):decision:blockListFraudCheck:score as varchar) as blockListFraudCheck,
-- parse_json(document):data:productExtension:partner as partner,
-- --parse_json(document):data:socure:fraud:scores as sigmaV3,
-- split_part(split_part((cast(parse_json(DOCUMENT):data:socure:fraud:scores as varchar)),':',3),',',1) as sigmaV3,
-- split_part(split_part((cast(parse_json(DOCUMENT):data:socure:synthetic:scores as varchar)),':',3),',',1) as socure_synthetic_score,
-- parse_json(document):data:socure:phoneRisk:score as phoneRisk,
-- parse_json(document):data:socure:namePhoneCorrelation:score as namePhoneCorrelation,
-- parse_json(document):data:socure:emailRisk:score as emailRisk,
-- parse_json(document):data:socure:phoneRisk:reasonCodes as phoneriskreasoncode,
-- parse_json(document):data:data:cmp:data:aggregatedMemberInfo:partyInfo:data:partyInfo:emails:emailAddress as emailAddress,
-- parse_json(document):data:experianSoftPull:fraudShieldIndicators as fraudShieldIndicators,
-- array_contains('06'::variant, parse_json(document):data:experianSoftPull:statements:typecode) as VSPhone,
-- parse_json(document):data:experianSoftPull:statements:statementText as statementText,
-- --array_contains('Device Countries Not Allowed'::variant, parse_json(document):threatmetrix.results.reason_code) as DeviceCountries,
-- parse_json(document):threatmetrix.results.true_ip_geo as trueIpGeo,
-- parse_json(document):threatmetrix.results.input_ip_geo as inputIpGeo,
-- parse_json(document):threatmetrix.results.tmx_summary_reason_code as sd_tmx_summary_reason_code,
-- parse_json(document):data:matchedBlackListItems as BL,
-- split_part(split_part((cast(parse_json(DOCUMENT):data:matchedBlackListItems as varchar)),':',3),',',1) as BLCatName,
-- split_part(split_part((cast(parse_json(DOCUMENT):data:matchedBlackListItems as varchar)),':',8),',',1) as BLCatValue,
-- parse_json(document):threatmetrix.results.policy_score as policyScore,
-- parse_json(document):decision:errors as Error,
-- document_type,
-- document
-- from TDM_RISK.CLEANSED.SAFE_DOCUMENT
-- where document_type = 'SAFE_DECISION_RESPONSE'
-- and date(CREATED_DT) in (select * from start_date)
-- --and to_date(CREATED_DT) BETWEEN '2022-07-27'and '2022-07-28'
-- --and userId in (24614307)
-- and product ='MONEY'
-- ) sd
-- left join TDM_RISK_MGMT_HUB.MODELED.SAFE_DOCUMENT_HISTORY sdh on sd.appID=sdh.business_application_id
-- ),


     application_data as
         (select *
          FROM (select distinct bapp.BUSINESS_ACCOUNT_APPLICATION_ID,
                                bapp.business_user_id,
                                bapp.created_date,
                                bapp.application_created_date,
                                bapp.application_source,
                                bapp.threat_metrix_event_id,
                                bapp.socure_event_id,
                                bapp.soft_pull_id,
                                bapp.went_to_outsort,
                                bapp.initial_application_decision,
                                bapp.initial_rejection_reason                                  as decline_reason, /*decline_reason og*/
--aa.attribute_value as business_account_number,
                                ma.ACCOUNT_ID                                                  as hased_business_account_id, --Changed
                                ma.one_CIP_decision_id,
                                ma.MONEY_APPLICATION_ID,
                                bapp.FINAL_REJECTION_REASON,
                                case
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'ExperianFrozen' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '2.1 Bureau lock or frozen'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'ExperianLocked' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '2.1 Bureau lock or frozen'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'AddressSeemsResidential' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.4 CIP - Address'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'I708Fail' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.4 CIP - Address'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'LowKycStateScore' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.4 CIP - Address'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'PhoneAddressMismatchFraud' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.4 CIP - Address'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'ExperianNotVerifyDOB' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.3 CIP - DOB'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'ExperianNotVerifyName' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.2 CIP - Name'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'ExperianNotVerifySSN' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.1 CIP - SSN'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'SocureCIPFail' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '3.1 CIP - SSN'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'FS12IndicatorPresent' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '4.2 Fraud - FS12'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'HighFraudScores' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '4.1 Fraud - Score Policy'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'PolicySocureChecksFailed' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '4.1 Fraud - Score Policy'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'ForeignIPAddress' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '4.3 Fraud - TMX'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'ThreatmetrixFail' and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '4.3 Fraud - TMX'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'ExistingMoneyAccount' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'ExistingMoneyAccount')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.1 Prescreen Failure - Existing Member'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'ExperianError' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'ExperianError')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.2 Prescreen Failure - Bureau Error'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'InvalidLocale' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'InvalidLocale')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.3 Prescreen Failure - Invalid State'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'SsnCollision' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'SsnCollision')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.4 Prescreen Failure - SSN Collision'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'BlockedAttributesFailure' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'BlockedAttributesFailure')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.5 Prescreen Failure - Block List'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'RedFlagsFailure' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'RedFlagsFailure')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.5 Prescreen Failure - Block List'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'RestrictionsInBankingProfile' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'RestrictionsInBankingProfile')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.5 Prescreen Failure - Block List'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'SSNFraudLikely' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'SSNFraudLikely')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.5 Prescreen Failure - Block List'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'SsnHotlisted' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'SsnHotlisted')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.5 Prescreen Failure - Block List'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'SsnInvalid' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'SsnInvalid')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.5 Prescreen Failure - Block List'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'DataSourceOutage' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'DataSourceOutage')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.6 Prescreen Failure - Bureau outage'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'ExperianUnavailable' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'ExperianUnavailable')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.6 Prescreen Failure - Bureau outage'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'PoliticalExposure' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'PoliticalExposure')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.7 Prescreen Failure - CDD'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'NonPermanentResident' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'NonPermanentResident')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.8 Prescreen Failure - NPR'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'OverusedPhoneNumber' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'OverusedPhoneNumber')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.9 Prescreen Failure - Overused Phone'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'UNDER_MINIMUM_AGE' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'UNDER_MINIMUM_AGE')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.10 Prescreen Failure - Underage'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'UnderAge' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'UnderAge')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.10 Prescreen Failure - Underage'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'ApplicationMaxDailyExceeded' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'ApplicationMaxDailyExceeded')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.11 Prescreen Failure - Velocity'
                                    WHEN (bapp.INITIAL_REJECTION_REASON = 'ApplicationMaxWeeklyExceeded' or
                                          (bapp.INITIAL_REJECTION_REASON is null and
                                           bapp.FINAL_REJECTION_REASON = 'ApplicationMaxWeeklyExceeded')) and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null)
                                        then '1.11 Prescreen Failure - Velocity'
                                    WHEN bapp.INITIAL_REJECTION_REASON = 'Untracked' or
                                         bapp.INITIAL_REJECTION_REASON is null and
                                         (bapp.final_application_decision <> 'CREATED' or
                                          bapp.final_application_decision is null) then '5.0 Others'
                                    else '6.0 Approved'
                                    end                                                        as decision_waterfall_07122022,
                                bapp.final_application_decision,
                                bapp.final_rejection_reason,
                                bapp.application_type,
                                bapp.account_offer_type,
                                bapp.device_type,
--                                 bapp.applicant_age,
                                bapp.INITIAL_DECISION_DATE,
                                bapp.FINAL_DECISION_DATE,
                                bapp.COHORT_NAME,
                                case
                                    when bapp.application_source = 'SAMSUNG' then 'SMBS Account'
                                    when bapp.application_source = 'SOFI' and
                                         bapp.account_offer_type in ('CHECKING_AND_SAVINGS', 'SAVINGS') then 'SoFi Bank'
                                    else 'Sofi Money'
                                    end                                                        as account_owner,

                                rank() over (partition by bapp.business_user_id, d.week_of_year_iso
                                    order by bapp.initial_decision_date desc )                 as last_app,

                                ccd.result                                                     as one_cip_result,
                                ccd.potential_miskeys                                          as one_cip_potential_miskeys,
                                CASE
                                    when ccd.potential_miskeys like '%SSN%' then 'CIP - SSN Failure'
                                    when ccd.potential_miskeys like '%NAME%' then 'CIP - NAME Failure'
                                    when ccd.potential_miskeys like '%DOB%' then 'CIP - DOB Failure'
                                    when ccd.potential_miskeys like '%ADDRESS%' then 'CIP - ADDRESS Failure'
                                    else 'None'
                                    END                                                        as one_cip_potential_miskeys_group,

                                parse_json(ccd.INPUT):socureCheck:kycReasonCodes::string       as kyc_reasoncodes,
                                parse_json(ccd.INPUT):socureCheck:watchlistReasonCodes::string as watchlist_reason_codes,
                                parse_json(ccd.INPUT):socureCheck:stateScore::string           as kyc_state_score

                from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_APPLICATIONS bapp
                         left join TDM_RISK_MGMT_HUB.summarized.rr_dates d
                                   on date(bapp.initial_decision_date) = d.calendar_date
                         left join tdm_money.modeled.money_application ma
                                   on bapp.BUSINESS_ACCOUNT_APPLICATION_ID = ma.ACCOUNT_APPLICATION_ID and
                                      ((bapp.application_source != 'SOFI' and ma.PRODUCT_TYPE = 'CMA') OR
                                       (bapp.application_source = 'SOFI' and ma.product_type = 'CHECKING'))

                         left join TDM_AML.CLEANSED.CIP_CIP_DECISION ccd
                                   on ccd.APP_ID = bapp.BUSINESS_ACCOUNT_APPLICATION_ID and
                                      ccd.product in ('BANK', 'MONEY') and ccd.decision_type = 'PRIMARY'
--and ccd.ID=ma.one_CIP_decision_id
                where date(bapp.application_created_date) in (select * from start_date)
--                   and bapp.COHORT_NAME <> 'CMA_UPGRADE'
                  and (bapp.ACCOUNT_OFFER_TYPE <> 'CMA_UPGRADE' or bapp.ACCOUNT_OFFER_TYPE is null)
                order by APPLICATION_CREATED_DATE desc) abc
          where last_app = 1),

     borrower_data as
         (select application_data.*,
                 bor.borrower_id,
                 bor.user_id,
                 bor.registration_date as profile_created_date,
                 case
                     -- when (extract(day from age(application_data.created_date,bor.registration_date))-1)<0 then 0
-- else (extract(day from age(application_data.created_date,bor.registration_date))-1)
                     when datediff('days', bor.registration_date, application_data.APPLICATION_CREATED_DATE) - 1 < 0
                         then 0
                     else datediff('days', bor.registration_date, application_data.APPLICATION_CREATED_DATE) - 1
                     end               As acct_profile_lag,
                 bor.first_name,
                 bor.last_name,
                 bor.date_of_birth,
                 bor.citizenship,
-- extract(year from age(application_data.created_date,bor.date_of_birth)) As Age,
                 bor.email,
                 bor.current_addr_line_1,
                 bor.current_addr_line_2,
                 bor.current_city,
                 bor.current_state,
                 bor.current_country_code,
                 bor.current_postal_code,
                 bor.current_phone_number

          from application_data
                   left join TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BORROWERS bor
                             on application_data.business_user_id = bor.user_id),

-----------------------------------------------------------------

-- tmx_data as (select distinct borrower_data.*,
--                              tmxp.THREAT_METRIX_PULL_DATE                                          as threat_metrix_pull_date,
--                              tmxp.THREAT_METRIX_ID                                                 as threat_metrix_id,
--                              tmxp.POLICY_SCORE                                                     as policy_score,
--                              tmxp.TRUE_IP_GEO                      as TRUE_IP_GEO,
--                              tmxp.INPUT_IP_GEO                      as INPUT_IP_GEO,
--                              tmxp.EVENT_TYPE                       as EVENT_TYPE,
--                              tmxp.TMX_SUMMARY_REASON_CODE                             as TMX_SUMMARY_REASON_CODE,
--                              tmxp.AGENT_TYPE                         as AGENT_TYPE,
--                              tmxp.OS                                         as OS
--              from borrower_data
--                       left join TDM_RISK_MGMT_HUB.SUMMARIZED.RR_THREAT_METRIX_PULL tmxp on
--                  (borrower_data.threat_metrix_event_id = cast(tmxp.EVENT_ID as text)
--                      and tmxp.EVENT_ID = (select distinct max(tmxp.EVENT_ID)
--                                                   from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_THREAT_METRIX_PULL tmx
--                                                   where cast(tmx.EVENT_ID as text) =
--                                                         borrower_data.threat_metrix_event_id))),

     tmx_data as (select distinct borrower_data.*,
                                  coalesce(tmxp.threat_metrix_pull_date,
                                           tmxp1.threat_metrix_pull_date)                 as threat_metrix_pull_date,
                                  coalesce(tmxp.threat_metrix_id, tmxp1.threat_metrix_id) as threat_metrix_id,
                                  coalesce(tmxp.policy_score, tmxp1.policy_score)         as policy_score,
                                  coalesce(tmxp.TRUE_IP_GEO, tmxp1.TRUE_IP_GEO)           as TRUE_IP_GEO,
                                  coalesce(tmxp.INPUT_IP_GEO, tmxp1.INPUT_IP_GEO)         as INPUT_IP_GEO,
                                  coalesce(tmxp.EVENT_TYPE, tmxp1.EVENT_TYPE)             as EVENT_TYPE,
                                  coalesce(tmxp.TMX_SUMMARY_REASON_CODE,
                                           tmxp1.TMX_SUMMARY_REASON_CODE)                 as TMX_SUMMARY_REASON_CODE,
                                  coalesce(tmxp.AGENT_TYPE, tmxp1.AGENT_TYPE)             as AGENT_TYPE,
                                  coalesce(tmxp.OS, tmxp1.OS)                             as OS
                  from borrower_data
                           left join TDM_RISK_MGMT_HUB.SUMMARIZED.RR_THREAT_METRIX_PULL tmxp on
                      (borrower_data.threat_metrix_event_id = cast(tmxp.event_id as text)
                          and tmxp.threat_metrix_id = (select distinct max(threat_metrix_id)
                                                       from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_THREAT_METRIX_PULL threat_metrix_pull
                                                       where cast(threat_metrix_pull.event_id as text) =
                                                             borrower_data.threat_metrix_event_id))
                           left join (select *,
                                             row_number() over (partition by USER_ID,kind_of_business order by created_datetime desc ) as row_num
                                      from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_THREAT_METRIX_PULL
                                      where kind_of_business = 'BANKING') tmxp1 on
                      borrower_data.USER_ID = tmxp1.USER_ID and tmxp1.row_num = 1 and
                      borrower_data.threat_metrix_event_id is null),

-----------------------------------------------------------------

     socure_data as (select bor.*,
                            created_datetime,
                            PARTY_ID,
                            APPLICATION_ID,
                            --SOCURE_EVENT_ID as SOCURE_ID,
                            ADDRESS_RISK_SCORE,
                            ADDRESS_RISK_REASON_CODES,
                            EMAIL_RISK_SCORE,
                            EMAIL_RISK_REASON_CODES,
                            PHONE_RISK_SCORE,
                            PHONE_RISK_REASON_CODES,
                            NAME_ADDRESS_CORRELATION_REASON_CODES,
                            NAME_ADDRESS_CORRELATION_SCORE,
                            NAME_EMAIL_CORRELATION_REASON_CODES,
                            NAME_EMAIL_CORRELATION_SCORE,
                            NAME_PHONE_CORRELATION_REASON_CODES,
                            NAME_PHONE_CORRELATION_SCORE,
                            SIGMA_SCORE_V3                                             as fraud_score_2,
                            SIGMA_SCORE_V4,
                            FRAUD_REASON_CODES,
                            -- SYNTHETIC_SCORE_V2 as socure_synthetic_score,
                            SYNTHETIC_REASON_CODES,
                            parse_json(SAFE_DOCUMENT_SOCURE_JSON):referenceId:: string as socure_business_id,
                            split_part(split_part(
                                               (cast(parse_json(SAFE_DOCUMENT_SOCURE_JSON):synthetic:scores as varchar)),
                                               ':', 3), ',', 1)                        as socure_synthetic_score

                     from tmx_data bor
                              left join TDM_RISK_MGMT_HUB.CLEANSED.SAFE_REQUEST_SOCURE soc
                                        on soc.APPLICATION_ID = bor.BUSINESS_ACCOUNT_APPLICATION_ID),


-------------------------------------------------------------------

     credit_data as (select *
                     from ((select socure_data.*,
                                   business_credit_pull_id      as business_credit_pull_id,
                                   cred.credit_pull_date        as credit_pull_date,
                                   cred.fico_score              as fico_score,
                                   cred.credit_locked           as credit_locked,
                                   cred.credit_frozen           as credit_frozen,
                                   cred.fraud_shield_indicators as fraud_shield_indicators
                            from socure_data
                                     left join TDM_RISK_MGMT_HUB.SUMMARIZED.RR_CREDIT_PULL cred
                                               on (socure_data.soft_pull_id = cast(cred.business_credit_pull_id as text))))),
-- left join (select *,row_number() over (partition by borrower_id,pull_type order by created_date desc ) as row_num from TDM_RISK_MGMT_HUB.MODELED.credit_pull where pull_type in ('MONEY','BANK-DDA-ACCOUNT') ) cred1
--       on socure_data.USER_ID = cred1.id and cred1.row_num=1)) as foo),

-------------------------------------------------------------------
     all_data as (select credit_data.*
-- ah.address_id
                  from credit_data),
-- left join TDM_RISK_MGMT_HUB.MODELED.address_history ah on credit_data.borrower_id = ah.borrower_id
--     and credit_data.application_created_date = ah.start_date),
--      where to_char(credit_data.application_created_date, 'YYYYMMDD')::integer>=20200330);

-------------------------------------------------------------------

     all_data_1 as
         (select *
          from (select *
                from all_data
                where to_char(application_created_date, 'YYYYMMDD')::integer >= 20190101) combined),

     Acq_data_all_v0 as (select *
                         from (SELECT distinct src.*
--             ,
--            case when src.business_credit_pull_id is null and src.socure_id is null then  1 else 0 end as pre_screen_failures_ind
                                             , case
--                                                    when src.final_application_decision <> 'CREATED'
                                                   when (src.final_application_decision <> 'CREATED' or
                                                         src.final_application_decision is null)
                                                       and src.decision_waterfall_07122022 like '%Prescreen Failure%'
                                                       then 1
                                                   else 0 end                                                   as pre_screen_failures_ind
                                             , risk.customer_risk_group
                                             , grp.customer_risk_group                                          as customer_risk_group_byAcct
                                             , case
                                                   when risk.account_restricted_reason like '%Onboarding%' then 1
                                                   else 0 end                                                   as onboard_restriction
                                             , case
                                                   when src.tmx_summary_reason_code like '%Device_Spoofing%' then 1
                                                   when src.tmx_summary_reason_code like '%GEO_Spoofing%' then 1
                                                   else 0 end                                                   as Device_geo_Spoofing
                                             , case
                                                   when src.agent_type = 'agent_mobile' and src.os = 'Android'
                                                       then '1: Mobile app and Android'
                                                   when src.agent_type = 'agent_mobile' and src.os = 'iOS'
                                                       then '2: Mobile app and iOS'
                                                   when src.agent_type = 'agent_mobile' then '3: Mobile app and other'
                                                   when src.agent_type = 'browser_mobile' and src.os = 'iOS'
                                                       then '4: Mobile web and iOS'
                                                   when src.agent_type = 'browser_mobile' and src.os = 'Android'
                                                       then '5: Mobile web and Android'
                                                   when src.agent_type = 'browser_mobile' then '6: Mobile web and other'
                                                   when src.agent_type = 'browser_computer' and src.os = 'Windows'
                                                       then '7: Computer and Windows'
                                                   when src.agent_type = 'browser_computer' and
                                                        (src.os = 'iOS' or src.os = 'OS X') then '8: Computer and Apple'
                                                   when src.agent_type = 'browser_computer' then '9: Computer and other'
                                                   else 'Unknown'
                                 end                                                                            as device_channel
                                             , DEVICE_TYPE                                                      as device_channel_v2
                                             , cast(src.policy_score as INTEGER)                                as tm_score
                                             , case
                                                   when cast(replace(src.policy_score, '"') as INTEGER) <= -35 and
                                                        cast(replace(src.policy_score, '"') as INTEGER) is not null
                                                       then 1
                                                   when src.tmx_summary_reason_code like '%Device_Spoofing%' then 1
                                                   when src.tmx_summary_reason_code like '%GEO_Spoofing%' then 1
                                                   else 0
                                 END                                                                            as Threat_Matrix_sortout
                                             , case
                                                   when (JSON_EXTRACT_PATH_TEXT(FRAUD_SHIELD_INDICATORS,
                                                                                'fraud_shield_indicators')) LIKE '%12%'
                                                       then 1
                                                   else 0 end                                                   as FS12_flag
                                             , case
                                                   when (JSON_EXTRACT_PATH_TEXT(FRAUD_SHIELD_INDICATORS,
                                                                                'fraud_shield_indicators')) LIKE '%01%'
                                                       then 1
                                                   else 0 end                                                   as FS01_flag
                                             , case
                                                   when (JSON_EXTRACT_PATH_TEXT(FRAUD_SHIELD_INDICATORS,
                                                                                'fraud_shield_indicators')) LIKE '%02%'
                                                       then 1
                                                   else 0 end                                                   as FS02_flag
                                             , case
                                                   when (JSON_EXTRACT_PATH_TEXT(FRAUD_SHIELD_INDICATORS,
                                                                                'fraud_shield_indicators')) LIKE '%03%'
                                                       then 1
                                                   else 0 end                                                   as FS03_flag

                                             , case
                                                   when (JSON_EXTRACT_PATH_TEXT(FRAUD_SHIELD_INDICATORS,
                                                                                'fraud_shield_indicators')) LIKE
                                                        '%01%' or
                                                        (JSON_EXTRACT_PATH_TEXT(FRAUD_SHIELD_INDICATORS,
                                                                                'fraud_shield_indicators')) LIKE
                                                        '%02%' or
                                                        (JSON_EXTRACT_PATH_TEXT(FRAUD_SHIELD_INDICATORS,
                                                                                'fraud_shield_indicators')) LIKE '%03%'
                                                       then 1
                                                   else 0 end                                                   as FS01_02_03_flag
                                             , CASE
                                                   when src.business_credit_pull_id is null then 'No Credit Pulled'
                                                   WHEN src.fico_score between 300 and 500 then '300-500'
                                                   WHEN src.fico_score between 501 and 540 then '501-540'
                                                   WHEN src.fico_score between 541 and 550 then '541-550'
                                                   WHEN src.fico_score between 551 and 575 then '551-575'
                                                   WHEN src.fico_score between 576 and 599 then '576-599'
                                                   when src.fico_score between 600 and 659 then '600-659'
                                                   when src.fico_score between 660 and 749 then '660-749'
                                                   when src.fico_score between 750 and 850 then '750-850'
                                                   when src.fico_score > 850 then ' FICO invalid'
                                                   when src.fico_score is null and
                                                        (src.credit_locked = true or src.credit_frozen = true)
                                                       then 'null-lock/frozen'
                                                   when src.fico_score is null and
                                                        (src.credit_locked = false and src.credit_frozen = false)
                                                       then 'null-else'
                                                   else 'Other' end
                                                                                                                as FICO_GRP
                                             --Sigma grp: <= 0.85, > 0.85 to 0.9, > 0.9 to 0.95, > 0.95 to 0.97, > 0.97 to 0.98, > 0.98 to 0.99, >0.99 to 0.995, > 0.995
                                             --Phone risk grp and Email risk grp: Same as Sigma grp
                                             , case
                                                   when cast(fraud_score_2 as decimal(10, 3)) >= 0 and
                                                        cast(fraud_score_2 as decimal(10, 3)) <= 0.30
                                                       then '1: [0.00-0.30]'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.40
                                                       then '2: (0.30-0.40]'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.50
                                                       then '3: (0.40-0.50]'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.60
                                                       then '4: (0.50-0.60]'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.80
                                                       then '5: (0.60-0.80]'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.85
                                                       then '6: (0.80-0.85]'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.90
                                                       then '7: (0.85-0.90]'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.97
                                                       then '8: (0.90-0.97)'
                                                   when cast(fraud_score_2 as decimal(10, 3)) > 0.97 then '9: [0.97-1]'
                                                   when fraud_score_2 is null then 'null'
                                                   else 'Other' end
                                                                                                                as Sigma_GRP

                                             , case
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) >= 0 and
                                                        cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.30
                                                       then '1: [0.00-0.30]'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.40
                                                       then '2: (0.30-0.40]'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.50
                                                       then '3: (0.40-0.50]'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.60
                                                       then '4: (0.50-0.60]'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.80
                                                       then '5: (0.60-0.80]'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.85
                                                       then '6: (0.80-0.85]'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.90
                                                       then '7: (0.85-0.90]'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) <= 0.97
                                                       then '8: (0.90-0.97)'
                                                   when cast(SIGMA_SCORE_V4 as decimal(10, 3)) > 0.97 then '9: [0.97-1]'
                                                   when SIGMA_SCORE_V4 is null then 'null'
                                                   else 'Other' end
                                                                                                                as Sigma_GRP_V4

                                             , case
                                                   when cast(socure_synthetic_score as decimal(10, 3)) >= 0 and
                                                        cast(socure_synthetic_score as decimal(10, 3)) <= 0.30
                                                       then '1: [0.00-0.30]'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) <= 0.40
                                                       then '2: (0.30-0.40]'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) <= 0.50
                                                       then '3: (0.40-0.50]'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) <= 0.60
                                                       then '4: (0.50-0.60]'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) <= 0.80
                                                       then '5: (0.60-0.80]'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) <= 0.85
                                                       then '6: (0.80-0.85]'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) <= 0.90
                                                       then '7: (0.85-0.90]'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) <= 0.97
                                                       then '8: (0.90-0.97)'
                                                   when cast(socure_synthetic_score as decimal(10, 3)) > 0.97
                                                       then '9: [0.97-1]'
                                                   when socure_synthetic_score is null then 'null'
                                                   else 'Other' end
                                                                                                                as Socure_Synthetic_Score_GRP


                                             , case
                                                   when cast(email_risk_score as decimal(10, 3)) >= 0 and
                                                        cast(email_risk_score as decimal(10, 3)) <= 0.30
                                                       then '1: [0.00-0.30]'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.40
                                                       then '2: (0.30-0.40]'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.50
                                                       then '3: (0.40-0.50]'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.60
                                                       then '4: (0.50-0.60]'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.80
                                                       then '5: (0.60-0.80]'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.85
                                                       then '6: (0.80-0.85]'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.90
                                                       then '7: (0.85-0.90]'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.97
                                                       then '8: (0.90-0.97)'
                                                   when cast(email_risk_score as decimal(10, 3)) <= 0.99
                                                       then '8: (0.97-0.99)'
                                                   when cast(email_risk_score as decimal(10, 3)) > 0.99 then '9: >0.99'
                                                   when email_risk_score is null then 'null'
                                                   else 'Other' end
                                                                                                                as Socure_EmailScore_GRP
                                             , case
                                                   when cast(phone_risk_score as decimal(10, 3)) >= 0 and
                                                        cast(phone_risk_score as decimal(10, 3)) <= 0.30
                                                       then '1: [0.00-0.30]'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.40
                                                       then '2: (0.30-0.40]'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.50
                                                       then '3: (0.40-0.50]'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.60
                                                       then '4: (0.50-0.60]'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.80
                                                       then '5: (0.60-0.80]'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.85
                                                       then '6: (0.80-0.85]'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.90
                                                       then '7: (0.85-0.90]'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.97
                                                       then '8: (0.90-0.97)'
                                                   when cast(phone_risk_score as decimal(10, 3)) <= 0.99
                                                       then '8: (0.97-0.99)'
                                                   when cast(phone_risk_score as decimal(10, 3)) > 0.99 then '9: >0.99'
                                                   when phone_risk_score is null then 'null'
                                                   else 'Other' end
                                                                                                                as Socure_PhoneScore_GRP
                                             , case
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) >= 0 and
                                                        cast(name_phone_correlation_score as decimal(10, 3)) <= 0.30
                                                       then '1: [0.00-0.30]'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.40
                                                       then '2: (0.30-0.40]'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.50
                                                       then '3: (0.40-0.50]'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.60
                                                       then '4: (0.50-0.60]'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.80
                                                       then '5: (0.60-0.80]'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.85
                                                       then '6: (0.80-0.85]'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.90
                                                       then '7: (0.85-0.90]'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.97
                                                       then '8: (0.90-0.97)'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) <= 0.99
                                                       then '8: (0.97-0.99)'
                                                   when cast(name_phone_correlation_score as decimal(10, 3)) > 0.99
                                                       then '9: >0.99'
                                                   when name_phone_correlation_score is null then 'null'
                                                   else 'Other' end
                                                                                                                as name_phone_correlation_GRP
                                             , case
                                                   when cast(name_email_correlation_score as decimal(10, 3)) >= 0 and
                                                        cast(name_email_correlation_score as decimal(10, 3)) <= 0.30
                                                       then '1: [0.00-0.30]'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.40
                                                       then '2: (0.30-0.40]'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.50
                                                       then '3: (0.40-0.50]'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.60
                                                       then '4: (0.50-0.60]'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.80
                                                       then '5: (0.60-0.80]'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.85
                                                       then '6: (0.80-0.85]'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.90
                                                       then '7: (0.85-0.90]'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.97
                                                       then '8: (0.90-0.97)'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) <= 0.99
                                                       then '8: (0.97-0.99)'
                                                   when cast(name_email_correlation_score as decimal(10, 3)) > 0.99
                                                       then '9: >0.99'
                                                   when name_email_correlation_score is null then 'null'
                                                   else 'Other' end
                                                                                                                as name_email_correlation_GRP
                                             , case
                                                   when cast(name_address_correlation_score as decimal(10, 3)) between 0 and 0.85
                                                       then '0.00-0.85'
                                                   when cast(name_address_correlation_score as decimal(10, 3)) between 0.85 and 0.90
                                                       then '0.85-0.90'
                                                   when cast(name_address_correlation_score as decimal(10, 3)) between 0.90 and 0.95
                                                       then '0.90-0.95'
                                                   when cast(name_address_correlation_score as decimal(10, 3)) between 0.95 and 0.97
                                                       then '0.95-0.97'
                                                   when cast(name_address_correlation_score as decimal(10, 3)) between 0.97 and 0.98
                                                       then '0.97-0.98'
                                                   when cast(name_address_correlation_score as decimal(10, 3)) between 0.98 and 0.99
                                                       then '0.98-0.99'
                                                   when cast(name_address_correlation_score as decimal(10, 3)) between 0.99 and 0.995
                                                       then '0.99-0.995'
                                                   when cast(name_address_correlation_score as decimal(10, 3)) > 0.995
                                                       then '>0.995'
                                                   when name_address_correlation_score is null then 'null'
                                                   else 'Other' end
                                                                                                                as name_address_correlation_GRP
                                             --TMX grp: > -30, -30 to -35, > -35 to -40, > -40 to -75, > -75 to -85, >-85 to -95, > -95
                                             , case
                                                   when cast(src.policy_score as INTEGER) > -30 then '1. > -30'
                                                   when cast(src.policy_score as INTEGER) <= -30 and
                                                        cast(src.policy_score as INTEGER) > -35 then '2. (-35,-30]'
                                                   when cast(src.policy_score as INTEGER) <= -35 and
                                                        cast(src.policy_score as INTEGER) > -40 then '3. (-40,-35]'
                                                   when cast(src.policy_score as INTEGER) <= -40 and
                                                        cast(src.policy_score as INTEGER) > -75 then '4. (-75,-40]'
                                                   when cast(src.policy_score as INTEGER) <= -75 and
                                                        cast(src.policy_score as INTEGER) > -85 then '5. (-85,-75]'
                                                   when cast(src.policy_score as INTEGER) <= -85 and
                                                        cast(src.policy_score as INTEGER) > -95 then '6. (-95,-85]'
                                                   when cast(src.policy_score as INTEGER) <= -90 then '7. <= -95'
                                                   else 'Null' end                                              as Threat_matrix_GRP
                                             , case
                                                   when
                                                       (EVENT_TYPE = 'account_creation' AND TRUE_IP_GEO != 'US' AND
                                                        TRUE_IP_GEO IS NOT NULL) OR
                                                       (EVENT_TYPE = 'account_creation' AND INPUT_IP_GEO != 'US' AND
                                                        INPUT_IP_GEO IS NOT NULL)
                                                       then 1
                                                   else 0 end                                                   as international_app
                                             , CASE
                                                   WHEN
                                                       kyc_reasoncodes like
                                                       '%R704%' --Address is correctional facility (Socure reason codes R704, R932)
                                                           OR kyc_reasoncodes like '%R932%'
                                                           OR kyc_reasoncodes like
                                                              '%R901%' --Invalid SSN (Socure reason codes R901, R913)
                                                           OR kyc_reasoncodes like '%R913%'
                                                           OR kyc_reasoncodes like
                                                              '%R907%' --Input SSN recorded as deceased (Socure reason codes R907, R909)
                                                           OR kyc_reasoncodes like '%R909%'
                                                           OR kyc_reasoncodes like
                                                              '%R911%' --Inquiry age younger than Social Security number issue date (Socure reason codes R911)
                                                           OR kyc_reasoncodes like
                                                              '%R941%' --Entered SSN associated with different name and address (Socure reason codes R941)
                                                           OR kyc_reasoncodes like
                                                              '%R947%' --Entered SSN not primary SSN for entered identity (Socure reason codes R947)
                                                           OR kyc_reasoncodes like
                                                              '%R953%' --Entered SSN possibly randomly issued by SSA but invalid when first associated with entered identity (Socure reason codes R953)
                                                           OR kyc_reasoncodes like
                                                              '%R955%' --Multiple identities associated with input SSN (Socure reason codes R955)
                                                           OR kyc_reasoncodes like
                                                              '%R956%' --Multiple SSNs reported with applicant (Socure reason codes R956)
                                                           OR kyc_reasoncodes like
                                                              '%I902%' --Entered name or address or SSN or DOB missing (Socure reason codes I902, I903, I904, I906)
                                                           OR kyc_reasoncodes like '%I903%'
                                                           OR kyc_reasoncodes like '%I904%'
                                                           OR kyc_reasoncodes like '%I906%'
                                                       THEN 1
                                                   ELSE 0
                                 END                                                                               KYC_hard_declines --  Socure Hard Decline #1

                                             , CASE
                                                   WHEN
                                                       kyc_reasoncodes like '%I909%'
                                                           OR kyc_reasoncodes like '%R903%'
                                                           OR kyc_reasoncodes like '%R920%'
                                                           OR kyc_reasoncodes like '%R922%'
                                                           OR kyc_reasoncodes like '%R923%'
                                                           OR kyc_reasoncodes like '%R933%'
                                                           OR kyc_reasoncodes like '%R939%'
                                                           OR kyc_reasoncodes like '%R946%'
                                                           OR kyc_reasoncodes like '%R954%'
                                                           OR kyc_reasoncodes like '%R940%'
                                                       THEN 1
                                                   ELSE 0
                                 END                                                                            AS Socure_Name_DOB_SSN_Fail
                                             , CASE
                                                   WHEN
                                                       address_risk_reason_codes like '%R708%'
                                                           OR address_risk_reason_codes like '%R704%'
                                                           OR address_risk_reason_codes like '%R707%'
                                                           OR address_risk_reason_codes like '%R711%'
                                                           OR address_risk_reason_codes like '%R709%'
                                                           OR kyc_reasoncodes like '%I911%'
                                                           OR kyc_reasoncodes like '%R972%'
                                                           OR kyc_reasoncodes like '%R963%'
                                                           OR kyc_reasoncodes like '%R964%'
                                                           OR kyc_reasoncodes like '%R973%'
                                                           or address_risk_reason_codes like '%R708%'
                                                           or (CAST(kyc_state_score as decimal(10, 3)) < 0.99
                                                           AND address_risk_reason_codes not like '%I708%')
                                                       THEN 1
                                                   ELSE 0 END                                                   AS Address_failure
                                             , CASE
                                                   WHEN (src.fico_score > 850 or (src.fico_score is null and
                                                                                  (src.credit_locked = false and src.credit_frozen = false)))
                                                       and name_address_correlation_score <= 0.99 and
                                                        to_char(application_created_date, 'YYYYMMDD')::integer >=
                                                        20191021 and
                                                        to_char(application_created_date, 'YYYYMMDD')::integer <=
                                                        20191023
                                                       then 1
                                                   else 0 end                                                   as Name_address_failure

                                             ---Address Verification = Fail
                                             ---(kyc_reasoncodes = I911, R708, R972, R963, R964, R973) or
                                             --(address_risk_reason_codes = R708) or
                                             ---Kyc.state <= 0.01 and kyc_reasoncodes not in (I708)

                                             , CASE WHEN watchlist_reason_codes like '%R186%' then 1 else 0 end as Socure_watch_list_failure

                                             , CASE
                                                   wHEN (cast(fraud_score_2 as decimal(10, 3)) > 0.95
                                                       or email_risk_score >= 0.99 or phone_risk_score >= 0.99) and
                                                        src.created_datetime <= '2019-11-21 13:00:00.00' and
                                                        fico_score between 550 and 850 THEN 1
                                                   wHEN (cast(fraud_score_2 as decimal(10, 3)) > 0.98
                                                       or email_risk_score >= 0.99 or phone_risk_score >= 0.99) and
                                                        src.created_datetime >= '2019-11-21 13:01:00.00' and
                                                        fico_score between 550 and 850 THEN 1
                                                   wHEN (cast(fraud_score_2 as decimal(10, 3)) > 0.95 or
                                                         email_risk_score >= 0.99 or phone_risk_score >= 0.99)
                                                       and (fico_score not between 550 and 850 OR
                                                            (fico_score is null and credit_locked = false and credit_frozen = false))
                                                       THEN 1
                                                   ELSE 0 END                                                   AS Socure_FraudScore_fail_old
                                             , CASE
                                                   wHEN (cast(fraud_score_2 as decimal(10, 3)) > 0.95
                                                       or email_risk_score >= 0.99 or phone_risk_score >= 0.99)
                                                       and src.created_datetime <= '2019-11-21 13:00:00.00'
                                                       and fico_score between 550 and 850 THEN 1
                                                   wHEN (cast(fraud_score_2 as decimal(10, 3)) > 0.98
                                                       or email_risk_score >= 0.99 or phone_risk_score >= 0.99)
                                                       and src.created_datetime >= '2019-11-21 13:01:00.00'
                                                       and src.created_datetime < '2020-10-21 17:00:00.00'
                                                       and fico_score between 550 and 850 THEN 1
                                                   wHEN (cast(fraud_score_2 as decimal(10, 3)) > 0.95 or
                                                         email_risk_score >= 0.99 or phone_risk_score >= 0.99)
                                                       and (fico_score not between 550 and 850 OR
                                                            (fico_score is null and credit_locked = false and credit_frozen = false))
                                                       and src.created_datetime < '2020-10-21 17:00:00.00' THEN 1
                                                   when src.created_datetime >= '2020-10-21 17:00:00.00' and
                                                        src.created_datetime <= '2020-11-05 17:00:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) > 0.91 or
                                                         email_risk_score >= 0.99 or phone_risk_score >= 0.99) THEN 1
                                                   when src.created_datetime >= '2020-11-05 17:00:00.00' and
                                                        src.created_datetime <= '2020-11-19 17:00:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) > 0.91
                                                            or (email_risk_score >= 0.99 and phone_risk_score >= 0.99)
                                                            ) THEN 1
                                                   when src.created_datetime >= '2020-11-19 17:00:00.00' and
                                                        src.created_datetime <= '2020-11-30 17:00:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) > 0.91
                                                            or (email_risk_score >= 0.99 and phone_risk_score >= 0.97)
                                                            ) THEN 1
                                                   when src.created_datetime >= '2020-11-30 17:00:00.00' and
                                                        src.created_datetime <= '2020-12-04 16:30:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) > 0.91
                                                            or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                            or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                            ) THEN 1
                                                   when src.created_datetime >= '2020-12-04 16:30:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) > 0.91
                                                            or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                            or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                            or (email_risk_score >= 0.91 and phone_risk_score >= 0.91)
                                                            or (email_risk_score >= 0.99)
                                                            or phone_risk_score >= 0.99
                                                            or (phone_risk_reason_codes like '%R615%'
                                                                and phone_risk_reason_codes like '%R601%'
                                                             )
                                                            ) THEN 1
                                                   when src.created_datetime >= '2021-01-12 19:00:00.00' and
                                                        src.created_datetime <= '2021-03-23 00:00:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) > 0.91
                                                            or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                                phone_risk_score >= 0.91)
                                                            or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                            or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                            or (email_risk_score >= 0.91 and phone_risk_score >= 0.91)
                                                            or (email_risk_score >= 0.99)
                                                            or phone_risk_score >= 0.99
                                                            or (phone_risk_reason_codes like '%R615%'
                                                                and phone_risk_reason_codes like '%R601%'
                                                             )
                                                            ) THEN 1
                                                   when src.created_datetime >= '2021-03-23 00:00:00.00' and
                                                        src.created_datetime <= '2021-04-29 00:00:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) >= 0.85
                                                            or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                                phone_risk_score >= 0.91)
                                                            or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                            or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                            or (email_risk_score >= 0.91 and phone_risk_score >= 0.91)
                                                            or (email_risk_score >= 0.99)
                                                            or phone_risk_score >= 0.99
                                                            or (phone_risk_reason_codes like '%R615%'
                                                                and phone_risk_reason_codes like '%R601%'
                                                             )
                                                            ) THEN 1
                                                   when src.created_datetime >= '2021-04-29 00:00:00.00' and
                                                        src.created_datetime <= '2021-12-14 00:00:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) >= 0.85
                                                            or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                                phone_risk_score >= 0.91)
                                                            or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                            or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                            or (email_risk_score >= 0.91 and phone_risk_score >= 0.91)
                                                            or (email_risk_score >= 0.99)
                                                            or phone_risk_score >= 0.90
                                                            or (phone_risk_score >= 0.80 AND
                                                                (phone_risk_reason_codes like '%R608%' or
                                                                 phone_risk_reason_codes like '%R601%'))
                                                            or (phone_risk_reason_codes like '%R615%' and
                                                                phone_risk_reason_codes like '%R601%')
                                                            ) THEN 1
                                                   when src.created_datetime >= '2021-12-14 00:00:00.00' and
                                                        (cast(fraud_score_2 as decimal(10, 3)) >= 0.85
                                                            or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                                phone_risk_score >= 0.91)
                                                            or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                            or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                            or (email_risk_score >= 0.91 and phone_risk_score >= 0.91)
                                                            or (email_risk_score >= 0.99)
                                                            or phone_risk_score >= 0.90
                                                            or (phone_risk_score >= 0.80 AND
                                                                (phone_risk_reason_codes like '%R608%' or
                                                                 phone_risk_reason_codes like '%R601%'))
                                                            or (phone_risk_reason_codes like '%R615%' and
                                                                phone_risk_reason_codes like '%R601%')
                                                            or
                                                         ((upper(Email) like '%GMX.COM%' OR upper(Email) like '%GMX.US%') AND
                                                          (email_risk_score >= 0.80))
                                                            ) THEN 1
                                                   ELSE 0 END                                                   AS Socure_FraudScore_fail
                                             , Case
                                                   when cast(fraud_score_2 as decimal(10, 3)) >= 0.97
                                                       or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                           phone_risk_score >= 0.91)
                                                       or (phone_risk_reason_codes like '%R615%' and
                                                           phone_risk_reason_codes like '%R601%')
                                                       or
                                                        ((upper(Email) like '%GMX.COM%' OR upper(Email) like '%GMX.US%') AND
                                                         (email_risk_score >= 0.80))
                                                       or (email_risk_score >= 0.99)
                                                       then '1: Hard Decline'
                                                   when
                                                       (cast(fraud_score_2 as decimal(10, 3)) > 0.85
                                                           or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                               phone_risk_score >= 0.91)
                                                           or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                           or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                           or (email_risk_score >= 0.91 and phone_risk_score >= 0.91)
                                                           or (email_risk_score >= 0.99)
                                                           or phone_risk_score >= 0.90
                                                           or (phone_risk_score >= 0.80 AND
                                                               (phone_risk_reason_codes like '%R608%' or
                                                                phone_risk_reason_codes like '%R601%'))
                                                           or (phone_risk_reason_codes like '%R615%' and
                                                               phone_risk_reason_codes like '%R601%')
                                                           ) THEN '2: Argos'
                                                   ELSE '3: BAU' END                                            AS fraud_Score_decision_order

                                             , Case
                                                   when cast(fraud_score_2 as decimal(10, 3)) >= 0.97
                                                       or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                           phone_risk_score >= 0.91)
                                                       or (phone_risk_reason_codes like '%R615%' and
                                                           phone_risk_reason_codes like '%R601%')
                                                       or
                                                        ((upper(Email) like '%GMX.COM%' OR upper(Email) like '%GMX.US%') AND
                                                         (email_risk_score >= 0.80))
                                                       or (email_risk_score >= 0.99)
                                                       then '1: Hard Decline'

                                                   when (phone_risk_score >= 0.60 and
                                                         cast(name_phone_correlation_score as decimal(10, 3)) < 0.5
                                                       AND (phone_risk_reason_codes like '%R601%' or
                                                            phone_risk_reason_codes like '%R604%' or
                                                            phone_risk_reason_codes like '%R605%' or
                                                            phone_risk_reason_codes like '%R606%'
                                                           OR phone_risk_reason_codes like '%R608%' OR
                                                            phone_risk_reason_codes like '%R617%' or
                                                            phone_risk_reason_codes like '%R622%' or
                                                            phone_risk_reason_codes like '%R623%'
                                                           or phone_risk_reason_codes like '%R642%' or
                                                            phone_risk_reason_codes like '%R646%')
                                                       ) then '3: Swap to Hard Decline - June Change'

                                                   when src.tmx_summary_reason_code like '%Device_Spoofing%' and
                                                        phone_risk_score >= 0.6
                                                       then '2: TMX Spoofing Device/GEO/Identity'
                                                   when src.tmx_summary_reason_code like '%GEO_Spoofing%' and
                                                        phone_risk_score >= 0.6
                                                       then '2: TMX Spoofing Device/GEO/Identity'
                                                   when (phone_risk_score >= 0.80
                                                       AND (phone_risk_reason_codes like '%R604%' or
                                                            phone_risk_reason_codes like '%R605%' or
                                                            phone_risk_reason_codes like '%R606%'
                                                           or phone_risk_reason_codes like '%R642%' or
                                                            phone_risk_reason_codes like '%R646%')
                                                       ) then '2: TMX Spoofing Device/GEO/Identity'

                                                   when
                                                       (cast(fraud_score_2 as decimal(10, 3)) > 0.85
                                                           or (cast(fraud_score_2 as decimal(10, 3)) >= 0.80 and
                                                               phone_risk_score >= 0.91)
                                                           or (email_risk_score > 0.94 and phone_risk_score > 0.6)
                                                           or (email_risk_score > 0.7 and phone_risk_score > 0.93)
                                                           or (email_risk_score >= 0.91 and phone_risk_score >= 0.91)
                                                           or (email_risk_score >= 0.99)
                                                           or phone_risk_score >= 0.90
                                                           or (phone_risk_score >= 0.80 AND
                                                               (phone_risk_reason_codes like '%R608%' or
                                                                phone_risk_reason_codes like '%R601%'))
                                                           or (phone_risk_reason_codes like '%R615%' and
                                                               phone_risk_reason_codes like '%R601%')
                                                           ) THEN '4: Argos'


                                                   ELSE '5: BAU' END                                            AS fraud_Score_decision_order_june2022

                                             , case
                                                   WHEN cast(fraud_score_2 as decimal(10, 3)) >= 0.95 or phone_risk_score >= 0.8
                                                       then '1:IF: Not Eligbile'
                                                   When risk.customer_risk_group = 'RG5' and
                                                        address_risk_reason_codes not like '%I708%' and
                                                        address_risk_reason_codes is not NULL then '1:IF Not Eligbile'
                                                   when src.final_application_decision <> 'CREATED'
                                                       then '1:IF: Not Eligbile'
                                                   else '2:IF Eligbile' end                                     as IF_eligiblity


                                             , case
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.65 and
                                                        email_risk_score <= 0.65 and phone_risk_score <= 0.65
                                                       then '1: Very Low (All LE0.65)'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.80 and
                                                        email_risk_score <= 0.80 and phone_risk_score <= 0.80
                                                       then '2: Low (All LE0.80)'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.91 and
                                                        email_risk_score <= 0.91 and phone_risk_score <= 0.91
                                                       then '3: Medium (All LE0.91)'
                                                   else '4: High'
                                 end                                                                            as applicant_group_socure_scores

                                             , case
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.60 and
                                                        email_risk_score <= 0.60 and phone_risk_score <= 0.60
                                                       then '1: Very Low (All LE0.60)'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.80 and
                                                        email_risk_score <= 0.80 and phone_risk_score <= 0.80
                                                       then '2: Low (All LE0.80)'
                                                   when cast(fraud_score_2 as decimal(10, 3)) <= 0.91 and
                                                        email_risk_score <= 0.91 and phone_risk_score <= 0.91
                                                       then '3: Medium (All LE0.91)'
                                                   else '4: High'
                                 end                                                                            as applicant_group_socure_scores_v2

                                             , case
                                                   when phone_risk_reason_codes like '%I618%' or
                                                        phone_risk_reason_codes like '%I610%' or
                                                        name_phone_correlation_reason_codes like '%I623%' or
                                                        name_phone_correlation_reason_codes like '%I624%' then 1
                                                   else 0
                                 end                                                                            as good_phone_indicator

                                             , case
                                                   when email_risk_reason_codes like '%I556%' or
                                                       --email_risk_reason_codes  like '%I553%' or
                                                        email_risk_reason_codes like '%I560%' or
                                                        email_risk_reason_codes like '%I561%' then 1
                                                   else 0
                                 end                                                                            as good_email_indicator

                                             , case
                                                   when address_risk_reason_codes like '%I708%'
                                                       then 'Address resolved to individual'
                                                   when address_risk_reason_codes like '%I610%'
                                                       then 'Address correlated with phone'
                                                   when length(address_risk_reason_codes) = 0
                                                       then 'Address resolved to individual'
                                                   else 'Others'
                                 end                                                                            as good_address_indicator

                                             , case
                                                   when COHORT_NAME = 'FUNDED_PL' or COHORT_NAME = 'FUNDED_REFI' or
                                                        COHORT_NAME = 'PL_BUNDLE_SKIP_KYC' then 1
                                                   else 0
                                 end                                                                            as Cohort_ind

                                             , case
                                                   when src.created_datetime >= '2020-10-21 17:00:00.00' and
                                                        cast(fraud_score_2 as decimal(10, 3)) > 0.91 then 1
                                                   else 0 end                                                   as new_sigma_score_cut_fail
                                             , CASE
                                                   WHEN src.created_datetime >= '2020-10-21 17:00:00.00' then 1
                                                   else 0 end                                                   as new_sigma_score_cut_data
                                             , CASE
                                                   WHEN src.created_datetime >= '2020-03-05 17:00:00.00' then 1
                                                   else 0 end                                                   as March05_fix
                                             , rank() over (partition by src.USER_ID,rd.week_of_year_iso
                                 order by src.threat_metrix_id desc )                                           as OrderNum
                               from all_data_1 src
                                        left join TDM_RISK_MGMT_HUB.summarized.rr_dates rd
                                                  on src.APPLICATION_CREATED_DATE = rd.CALENDAR_DATE
                                        left join bankAcct_riskGrp_byAcct grp ON src.USER_ID = grp.USER_ID
                                        left join bankAcct_riskGrp risk ON src.USER_ID = risk.USER_ID

                               --         left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS grp  ON  src.business_account_number=grp.business_account_number
--                left join (     select
--         rd.month_and_year,
--        rd.year,
--        rd.week_of_year_iso,
--        rd.week_and_year_iso,
--         ba.business_account_number, ba.account_closed_reason, ba.account_restricted_reason, ba.customer_risk_group
-- from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_ACCOUNT_DAILY_FACTSadf
-- left join TDM_RISK_MGMT_HUB.MODELED.dates rd on badf.reporting_date_id=rd.date_id
-- left join TDM_RISK_MGMT_HUB.Summarized.RR_BANKING_ACCOUNTS ba on ba.banking_account_id=badf.banking_account_id
-- left join TDM_RISK_MGMT_HUB.MODELED.dates ad on ba.account_open_date=ad.calendar_date
-- where (rd.calendar_date=current_date-1)) grp ON  src.business_account_number=grp.business_account_number
                               where src.application_created_date >= '2019-01-01') AA
         --  where OrderNum = 1
     ),

     Acq_data_v1 as (SELECT distinct a.*,
--         b.removed_restriction,
                                     floor(to_char(application_created_date, 'YYYYMMDD')::integer / 100)  as Appmonth,
                                     to_char(application_created_date, 'YYYYMMDD')::integer               as AppDate,
                                     dates.calendar_date                                                  as calendar_date,
                                     dates.week_and_year_iso                                              as AppWeek,
                                     dates.week_of_year_iso,
                                     dates.quarter_and_year,
--         case  when a.business_account_number > 0 then 1 else 0 end as bank_acct_exist,
--            case  when a.business_account_number is not null then 1 else 0 end as
                                     case when a.final_application_decision = 'CREATED' then 1 else 0 end as
                                                                                                             bank_acct_exist,

                                     case
                                         when pre_screen_failures_ind = 1 then 'Pre Screen Fails'
                                         when a.INITIAL_APPLICATION_DECISION = 'PENDING' and
                                              datediff('day', a.INITIAL_DECISION_DATE, a.FINAL_DECISION_DATE) >= 30
                                             then 'Argos/DocV - No Upload'
                                         when (a.initial_application_decision = 'PENDING')
                                             and (a.final_application_decision = 'HARD_FAILED' or
                                                  a.final_application_decision = 'DELETED')
                                             then 'Argos/DocV - Hard Decline'
                                         when upper(vd.validated_decision) in ('ERROR', 'FAIL')
                                             and (a.final_application_decision = 'HARD_FAILED' or
                                                  a.final_application_decision = 'DELETED')
                                             then 'Argos/DocV - Hard Decline'
                                         when a.initial_application_decision = 'PENDING' and
                                              a.final_application_decision is null
                                             then 'Argos/DocV - Pending'
                                         when a.initial_application_decision = 'PENDING' and
                                              a.final_application_decision = 'CREATED'
                                             then 'Argos/DocV - Approved'
                                         when a.initial_application_decision = 'CREATED' and
                                              a.final_application_decision = 'CREATED'
                                             and a.decline_reason is not null
                                             then 'Argos/DocV - Approved'
                                         when a.initial_application_decision = 'CREATED' and
                                              a.final_application_decision = 'CREATED'
                                             and vd.validated_decision in ('PASS')
                                             then 'Argos/DocV - Approved'
                                         when (a.initial_application_decision = 'HARD_FAILED' or
                                               a.INITIAL_APPLICATION_DECISION = 'DELETED')
                                             and (a.final_application_decision = 'HARD_FAILED' or
                                                  a.final_application_decision = 'DELETED')
                                             then 'Hard Decline'
                                         when a.INITIAL_APPLICATION_DECISION != 'PENDING' and
                                              a.final_application_decision = 'CREATED'
                                             and a.decline_reason is null
                                             then 'Systemic Approved'
                                         else 'Systemic Approved'
                                         end                                                              as application_status,

                                     case
                                         when bach.INVITED_USER_ID is not null then 'secondary_applicant'
                                         else 'primary_applicant' end                                     as applicant_type,

                                     case
                                         when vd.validated_decision is not null then vd.validated_decision
                                         else 'NA' end                                                    as veriff_approved


                     from Acq_data_all_v0 a
                              left join TDM_RISK_MGMT_HUB.summarized.rr_dates dates
                                        on dates.date_id = to_char(application_created_date, 'YYYYMMDD')::integer
                              left join TDM_RISK_MGMT_HUB.SUMMARIZED.RR_BANKING_JOINT_ACCOUNT_CONVERSION_HISTORY bach
--                               left join TDM_RISK_MGMT_HUB.MODELED.MODELED_BANKING_JOINT_ACCOUNT_CONVERSION_HISTORY bach
                                        on a.USER_ID = bach.INVITED_USER_ID
                              left join veriff_data as vd on a.user_id = vd.party_id and
                                                             a.BUSINESS_ACCOUNT_APPLICATION_ID =
                                                             vd.ACCOUNT_APPLICATION_ID),

     CSM_data as
         (select distinct user_id, date(credit_monitoring_onboarded_Date) as csm_onboarded_date
          from TDM_RELAY.CLEANSED.DB_ADVICE_USER_PROFILE
          where CREDIT_MONITORING_ONBOARDED = true
            and user_id in (select distinct user_id from Acq_data_v1)),

     relay_data as
         (select distinct user_id, date(created_date) as relay_onboarded_date
          from TDM_RELAY.CLEANSED.DB_ADVICE_USER_PROFILE
          where USER_ID in (select DISTINCT(DB_INSTITUTION_CONNECTION.USER_ID)
                            from TDM_RELAY.CLEANSED.DB_INSTITUTION_CONNECTION
                            where ACCOUNT_SOURCE_TYPE_CODE = 'PLAID')
            and user_id in (select distinct user_id from Acq_data_v1)),

     customer_aggregate AS
         (select user_id,
                 cross_sell_product_1_type,
                 case
                     when sl_open_date is not null then sl_open_date
                     when pl_open_date is not null then pl_open_date
                     else invest_open_date end as cross_sell_product_open_date
                  ,
                 case
                     when cross_sell_product_1_type = 'SL' then sl_original_amount
                     when cross_sell_product_1_type = 'PL' then pl_original_amount
                     when cross_sell_product_1_type = 'WEALTH' then invest_accounts_balance
                     else 0 end                as cross_sell_product_balance
          from TDM_RISK_MGMT_HUB.SUMMARIZED.RR_MEMBER_SUMMARY_DAILY
          where cross_sell_product_1_type in ('PL', 'SL', 'WEALTH')
            and current_member_ind = true
            and reporting_date = current_date - 1),

     safe_pii as (select distinct PARTY_ID,
                                  max(DATE_OF_BIRTH) as DATE_OF_BIRTH_pii
                  from tdm_risk_mgmt_hub.cleansed.safe_request_party pii
                  where pii.PARTY_ID in (select distinct BUSINESS_USER_ID from application_data)
                  group by 1),

     itin as (SELECT party_id         as ITIN_PARTY_ID
                   , date(updated_dt) as latest_date
                   , 'true'           as ITIN_ind
              from TDM_CUSTOMERS.CLEANSED.uno_onboarding_applicant
              where 1 = 1
                and product = 'MONEY'
                and updated_dt >= '2024-01-01'
                and JSON_EXTRACT_PATH_TEXT(PLAN_STATUS, 'data:itin') is not null
              order by updated_dt desc),

     -------------------------------Promoter & Referral Data Start---------------------------------
     referral_referre AS
         (select *
          from (select distinct
                    -- cast(promoter_party_id as varchar) as promoter_party_id,
                    -- cast(prospect_party_id as varchar) as prospect_party_id,
                    prospect_party_id,
                    date(aa_prospect_created_dt)              as referral_date,
                    promoter_party_id,
                    row_number() over (partition by prospect_party_id
                        order by aa_prospect_created_dt desc) as order_num_prospect
                from (select *
                      from tdm_member.modeled.gp_promoter_prospect_activity
                      where prospect_party_id != promoter_party_id)
                where date(aa_prospect_created_dt) > '2018-01-01'
                  and PROMOTER_PARTY_ID != -5041) abc
          where order_num_prospect = 1),

     referral_account_details AS
         (select distinct user_id
                        , account_open_date
          from TDM_MONEY.MODELED.FACT_MEMBER_V2
          where REPORT_DATE = current_Date - 2
            and user_id in (select distinct promoter_party_id from referral_referre)),

     referral_referre_v2 as
         (select rr.*, rad.account_open_date as promoter_account_open_date
          from referral_referre rr
                   left join referral_account_details rad
                             on rr.promoter_party_id = rad.user_id and rr.referral_date >= rad.account_open_date
          qualify
              row_number() over (partition by rr.promoter_party_id,rr.prospect_party_id order by rad.account_open_date desc) =
              1),

     prospect_promoter as
         (select rr.*,
                 rr1.promoter_party_id                                as promoter_party_id_1,
                 rr1.promoter_account_open_date                       as promoter_account_open_date_1,
                 rr1.referral_date                                    as referral_date_1,
                 rr2.promoter_party_id                                as promoter_party_id_2,
                 rr2.promoter_account_open_date                       as promoter_account_open_date_2,
                 rr2.referral_date                                    as referral_date_2,
                 rr3.promoter_party_id                                as promoter_party_id_3,
                 rr3.promoter_account_open_date                       as promoter_account_open_date_3,
                 rr3.referral_date                                    as referral_date_3,
                 rr4.promoter_party_id                                as promoter_party_id_4,
                 rr4.promoter_account_open_date                       as promoter_account_open_date_4,
                 rr4.referral_date                                    as referral_date_4,
                 rr5.promoter_party_id                                as promoter_party_id_5,
                 rr5.promoter_account_open_date                       as promoter_account_open_date_5,
                 rr5.referral_date                                    as referral_date_5,
                 rr6.promoter_party_id                                as promoter_party_id_6,
                 rr6.promoter_account_open_date                       as promoter_account_open_date_6,
                 rr6.referral_date                                    as referral_date_6,
                 (rr.referral_date - rr.promoter_account_open_date)   as tenure,
                 (rr1.referral_date - rr1.promoter_account_open_date) as tenure_1,
                 (rr2.referral_date - rr2.promoter_account_open_date) as tenure_2,
                 (rr3.referral_date - rr3.promoter_account_open_date) as tenure_3,
                 (rr4.referral_date - rr4.promoter_account_open_date) as tenure_4,
                 (rr5.referral_date - rr5.promoter_account_open_date) as tenure_5,
                 (rr6.referral_date - rr6.promoter_account_open_date) as tenure_6
          from referral_referre_v2 rr
                   left join referral_referre_v2 rr1
                             on rr.promoter_party_id = rr1.prospect_party_id
                   left join referral_referre_v2 rr2
                             on rr1.promoter_party_id = rr2.prospect_party_id
                   left join referral_referre_v2 rr3
                             on rr2.promoter_party_id = rr3.prospect_party_id
                   left join referral_referre_v2 rr4
                             on rr3.promoter_party_id = rr4.prospect_party_id
                   left join referral_referre_v2 rr5
                             on rr4.promoter_party_id = rr5.prospect_party_id
                   left join referral_referre_v2 rr6
                             on rr5.promoter_party_id = rr6.prospect_party_id
          where rr.promoter_party_id != rr.prospect_party_id
            and (rr1.promoter_party_id != rr1.prospect_party_id or rr1.promoter_party_id is null)
            and (rr2.promoter_party_id != rr2.prospect_party_id or rr2.promoter_party_id is null)
            and (rr3.promoter_party_id != rr3.prospect_party_id or rr3.promoter_party_id is null)
            and (rr4.promoter_party_id != rr4.prospect_party_id or rr4.promoter_party_id is null)
            and (rr5.promoter_party_id != rr5.prospect_party_id or rr5.promoter_party_id is null)
            and (rr6.promoter_party_id != rr6.prospect_party_id or rr6.promoter_party_id is null)),

     prospect_promoter_initial as
         (select prospect_party_id,
                 case
                     when promoter_party_id is not null and promoter_party_id_1 is null then '1'
                     when promoter_party_id_1 is not null and promoter_party_id_2 is null then '2'
                     when promoter_party_id_2 is not null and promoter_party_id_3 is null then '3'
                     when promoter_party_id_3 is not null and promoter_party_id_4 is null then '4'
                     when promoter_party_id_4 is not null and promoter_party_id_5 is null then '5'
                     when promoter_party_id_5 is not null then '5+'
                     end as referral_chain_velocity,
                 case
                     when tenure_1 is null then tenure
                     when tenure_2 is null then (tenure + tenure_1) / 2
                     when tenure_3 is null then (tenure + tenure_1 + tenure_2) / 3
                     when tenure_4 is null then (tenure + tenure_1 + tenure_2 + tenure_3) / 4
                     when tenure_5 is null then (tenure + tenure_1 + tenure_2 + tenure_3 + tenure_4) / 5
                     when tenure_6 is null then (tenure + tenure_1 + tenure_2 + tenure_3 + tenure_4 + tenure_5) / 6
                     else (tenure + tenure_1 + tenure_2 + tenure_3 + tenure_4 + tenure_5 + tenure_6) / 7 end
                         as avg_tenure_of_promoters
          from prospect_promoter),

     prospect_promoter_final as
         (select *,
                 case
                     when avg_tenure_of_promoters >= 0 and avg_tenure_of_promoters < 7 then '[0-7) Days'
                     when avg_tenure_of_promoters >= 7 and avg_tenure_of_promoters < 30 then '[7-30) Days'
                     when avg_tenure_of_promoters >= 30 and avg_tenure_of_promoters < 60 then '[30-60) Days'
                     when avg_tenure_of_promoters >= 60 and avg_tenure_of_promoters < 90 then '[60-90) Days'
                     when avg_tenure_of_promoters >= 90 then '>=90 Days'
                     end as avg_tenure_of_promoters_range
          from prospect_promoter_initial),

     Acq_data_v2_initial as (SELECT distinct acq.*,
                                             closed.*,
                                             mc.*,
                                             case
                                                 when acq.application_status = 'Approved' and
                                                      customer_risk_group is null and
                                                      customer_risk_group_byAcct in ('RG1', 'RG2', 'RG3', 'RG4', 'RG5')
                                                     then customer_risk_group_byAcct
                                                 else customer_risk_group end                                                   as customer_risk_group_updated,

                                             case
                                                 when good_phone_indicator = 1 and good_email_indicator = 1
                                                     then '1: Good phone & email'
                                                 when good_phone_indicator = 1 and good_email_indicator = 0
                                                     then '2: Good phone only'
                                                 when good_phone_indicator = 0 and good_email_indicator = 1
                                                     then '3: Good email only'
                                                 else '4: others'
                                                 end                                                                            as applicant_group_socure_reasoncode_v1,

                                             case
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'ExistingMoneyAccount'
                                                     then 'PS01_Existing_Money_Account'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'NonPermanentResident'
                                                     then 'PS02_NPR'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'SsnCollision'
                                                     then 'PS03_SSN_COLLISION'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason in ('UnderAge', 'UNDER_MINIMUM_AGE')
                                                     then 'PS04_UNDER_AGE'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'PoliticalExposure'
                                                     then 'PS05_POLITICAL_EXPOSURE'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'RedFlagsFailure'
                                                     then 'PS06.1_RED_FLAGS'
                                                 when pre_screen_failures_ind = 1 and
                                                      (decline_reason = 'BlockedAttributesFailure' or
                                                       decline_reason = 'SsnHotlisted') then 'PS06.2_BLOCK_ATTRIBUTES'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason = 'ApplicationMaxDailyExceeded'
                                                     then 'PS07_DAILY_MAX'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason = 'ApplicationMaxWeeklyExceeded'
                                                     then 'PS08_WEEKLY_MAX'
                                                 when pre_screen_failures_ind = 1 and decline_reason is null
                                                     then 'PS09_OTHERS'

                                                 when (credit_frozen = true) then '2.1 Bureau lock or frozen'
                                                 when (credit_locked = true and credit_frozen = false)
                                                     then '2.1 Bureau lock or frozen'
                                                 when (created_datetime is null) and
                                                      (credit_locked = false and credit_frozen = false) and
                                                      bank_acct_exist = 0
                                                     then 'HD02_Bureau_Error_codes'

                                                 -- Watchlist Failure
                                                 when Socure_watch_list_failure = 1 then '3.1 CIP - SSN'

                                                 -- Global SSN Failures
                                                 when kyc_reasoncodes like '%R907%' or kyc_reasoncodes like '%R909%'
                                                     then '3.1 CIP - SSN'

                                                 -- CIP SSN Check
                                                 when (kyc_reasoncodes like '%R901%'
                                                     OR kyc_reasoncodes like '%R911%'
                                                     OR kyc_reasoncodes like '%R913%'
                                                     OR kyc_reasoncodes like '%R920%'
                                                     OR kyc_reasoncodes like '%R923%'
                                                     OR kyc_reasoncodes like '%R940%'
                                                     OR kyc_reasoncodes like '%R941%'
                                                     OR kyc_reasoncodes like '%R947%'
                                                     OR kyc_reasoncodes like '%R953%'
                                                     or kyc_reasoncodes like '%R954%'
                                                     or kyc_reasoncodes like '%R955%'
                                                     or kyc_reasoncodes like '%R956%')
                                                     and bank_acct_exist = 0
                                                     then '3.1 CIP - SSN'

                                                 -- CIP NAme Check
                                                 when (
                                                          kyc_reasoncodes like '%R933%'
                                                              OR kyc_reasoncodes like '%R934%'
                                                              OR kyc_reasoncodes like '%R939%'
                                                          )
                                                     and bank_acct_exist = 0
                                                     then '3.2 CIP - Name'

                                                 -- CIP DOB Check
                                                 when (
                                                          kyc_reasoncodes like '%R922%'
                                                              OR kyc_reasoncodes like '%R903%'
                                                          )
                                                     and bank_acct_exist = 0
                                                     then '3.3 CIP - DOB'

                                                 -- Socure Global Address Check
                                                 when (
                                                          address_risk_reason_codes like '%R704%'
                                                              OR address_risk_reason_codes like '%R708%'
                                                              OR address_risk_reason_codes like '%R707%'
                                                              OR address_risk_reason_codes like '%R711%'
                                                          )
                                                     and bank_acct_exist = 0
                                                     then '3.4 CIP - Address'

-- Socure Fraud Address Check
                                                 when (
                                                          address_risk_reason_codes like '%R709%'
                                                              OR kyc_reasoncodes like '%R963%'
                                                              OR kyc_reasoncodes like '%R964%'
                                                              OR (CAST(kyc_state_score as decimal(10, 3)) < 0.99
                                                              AND address_risk_reason_codes not like '%I708%')
                                                          )
                                                     and bank_acct_exist = 0
                                                     then '3.4 CIP - Address'

-- Socure Fraud Check fails
                                                 when fraud_Score_decision_order_june2022 = '1: Hard Decline' and
                                                      bank_acct_exist = 0
                                                     then '4.1.1 Fraud - legacy Score Policy'
                                                 when fraud_Score_decision_order_june2022 =
                                                      '3: Swap to Hard Decline - June Change' and
                                                      bank_acct_exist = 0 and good_phone_indicator = 0 and
                                                      good_email_indicator = 1
                                                     then '4.1.2 Fraud - June Change - Only good email'
                                                 when fraud_Score_decision_order_june2022 =
                                                      '3: Swap to Hard Decline - June Change' and
                                                      bank_acct_exist = 0 and good_phone_indicator = 0 and
                                                      good_email_indicator = 0
                                                     then '4.1.3 Fraud - June Change - All bad'
                                                 when fraud_Score_decision_order_june2022 =
                                                      '3: Swap to Hard Decline - June Change' and bank_acct_exist = 0
                                                     then '4.1.4 Fraud - June Change - Others'
                                                 when fraud_Score_decision_order_june2022 =
                                                      '2: TMX Spoofing Device/GEO/Identity' and bank_acct_exist = 0
                                                     then '4.1.5 Fraud - TMX Spoofing'
                                                 when fraud_Score_decision_order_june2022 = '4: Argos' and bank_acct_exist = 0
                                                     then '4.1.6 Fraud - IDV'


--TMX Check

                                                 when international_app = 1 and FS12_flag = 0
                                                     then '4.2 Fraud - TMX'

                                                 when (Threat_Matrix_sortout = 1 and FS12_flag = 0)
                                                     and bank_acct_exist = 0
                                                     then '4.2 Fraud - TMX'

--FS12 Check
                                                 when (FS12_flag = 1)
                                                     and onboard_restriction = 1
                                                     then '4.3 Fraud - FS12'

                                                 when (FS12_flag = 1)
                                                     and onboard_restriction = 0
                                                     and bank_acct_exist = 0
                                                     then '4.3 Fraud - FS12'

                                                 when business_credit_pull_id = 0 and (bank_acct_exist = 0 or Cohort_ind = 1)
                                                     then 'OLD00_no_bureau_pulled'
                                                 else 'AP01_Approved' end                                                       as decision_order,

                                             case
                                                 when pre_screen_failures_ind = 1 and
                                                      acq.decline_reason = 'ExistingMoneyAccount'
                                                     then 'PS01_Existing_Money_Account'
                                                 when pre_screen_failures_ind = 1 and
                                                      acq.decline_reason = 'NonPermanentResident' then 'PS02_NPR'
                                                 when pre_screen_failures_ind = 1 and acq.decline_reason = 'SsnCollision'
                                                     then 'PS03_SSN_COLLISION'
                                                 when pre_screen_failures_ind = 1 and
                                                      acq.decline_reason in ('UnderAge', 'UNDER_MINIMUM_AGE')
                                                     then 'PS04_UNDER_AGE'
                                                 when pre_screen_failures_ind = 1 and acq.decline_reason = 'PoliticalExposure'
                                                     then 'PS05_POLITICAL_EXPOSURE'
                                                 when pre_screen_failures_ind = 1 and acq.decline_reason = 'RedFlagsFailure'
                                                     then 'PS06_RED_FLAGS'
                                                 when acq.application_status = 'Pre Screen Failures' and
                                                      acq.decline_reason is null then 'PS07_Unknown_Fails'
                                                 when (credit_frozen = true) then 'HD00_Bureau_frozen'
                                                 when (credit_locked = true and credit_frozen = false)
                                                     then 'HD01_Bureau_lock'
                                                 when (created_datetime is null) and
                                                      (credit_locked = false and credit_frozen = false) and
                                                      bank_acct_exist = 0
                                                     then 'HD02_Bureau_Error_codes'

                                                 -- Socure CIP Check
                                                 when
                                                     (Socure_Name_DOB_SSN_Fail = 1 or Socure_watch_list_failure = 1) and
                                                     bank_acct_exist = 0
                                                     then 'HD03_Socure_CIP_Check'

                                                 when (Socure_Name_DOB_SSN_Fail = 1 or Socure_watch_list_failure = 1)
                                                     and (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP02_Socure_CIP_Check_Approve'

                                                 when (Socure_Name_DOB_SSN_Fail = 1 or Socure_watch_list_failure = 1)
                                                     and (Threat_Matrix_sortout = 1) and FS12_flag = 0 and
                                                      bank_acct_exist = 1
                                                     then 'SD00_SortOut_due_to_TMX'

                                                 when (Socure_Name_DOB_SSN_Fail = 1 or Socure_watch_list_failure = 1)
                                                     and (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1 and onboard_restriction = 1
                                                     then 'SD01_SortOut_due_to_FS12'

                                                 when (Socure_Name_DOB_SSN_Fail = 1 or Socure_watch_list_failure = 1)
                                                     and (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'SD01.1_FS12_Systematic_Approved'


                                                 -- Socure Address Check
                                                 when (Address_failure = 1) and bank_acct_exist = 0
                                                     then 'HD04_Socure_Address_fails'

                                                 when (Address_failure = 1) and
                                                      (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP03_Socure_Address_Check_Approve'

                                                 when (Address_failure = 1) and (Threat_Matrix_sortout = 1) and
                                                      FS12_flag = 0 and bank_acct_exist = 1
                                                     then 'SD00_SortOut_due_to_TMX'

                                                 when (credit_locked = false and credit_frozen = false)
                                                     and (Address_failure = 1) and
                                                      (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1 and onboard_restriction = 1
                                                     then 'SD01_SortOut_due_to_FS12'

                                                 when (credit_locked = false and credit_frozen = false)
                                                     and (Address_failure = 1) and
                                                      (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'SD01.1_FS12_Systematic_Approved'

-- Socure reason code Check fails
                                                 when (KYC_hard_declines = 1) and bank_acct_exist = 0
                                                     then 'HD05_Socure_other_fails'

                                                 when (KYC_hard_declines = 1) and
                                                      (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP04_Socure_other_Check_Approve'

                                                 when (KYC_hard_declines = 1) and (Threat_Matrix_sortout = 1) and
                                                      FS12_flag = 0 and bank_acct_exist = 1
                                                     then 'SD00_SortOut_due_to_TMX'

                                                 when (KYC_hard_declines = 1) and
                                                      (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1 and onboard_restriction = 1
                                                     then 'SD01_SortOut_due_to_FS12'

                                                 when (KYC_hard_declines = 1) and
                                                      (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'SD01.1_FS12_Systematic_Approved'


-- Socure Fraud Check fails
                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 1 and bank_acct_exist = 0
                                                     then 'HD06_Socure_Fraud_Score'

                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 1 and
                                                      (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP05_Socure_Fraud_Sc_Approve'

                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 1 and (Threat_Matrix_sortout = 1) and
                                                      FS12_flag = 0 and bank_acct_exist = 1
                                                     then 'SD00_SortOut_due_to_TMX'

                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 1 and
                                                      (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1 and onboard_restriction = 1
                                                     then 'SD01_SortOut_due_to_FS12'

                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 1 and
                                                      (FS12_flag = 1 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'SD01.1_FS12_Systematic_Approved'

                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 0
                                                     and (Threat_Matrix_sortout = 1)
                                                     and FS12_flag = 0
                                                     then 'SD00_SortOut_due_to_TMX'

                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 0
                                                     and (FS12_flag = 1 and Threat_Matrix_sortout = 0)
                                                     and onboard_restriction = 1
                                                     then 'SD01_SortOut_due_to_FS12'

                                                 when KYC_hard_declines = 0
                                                     and (Socure_Name_DOB_SSN_Fail = 0 and Address_failure = 0 and
                                                          Socure_watch_list_failure = 0)
                                                     and Socure_FraudScore_fail = 0
                                                     and (FS12_flag = 1 and Threat_Matrix_sortout = 0)
                                                     then 'SD01.1_FS12_Systematic_Approved'

                                                 when business_credit_pull_id = 0 and (bank_acct_exist = 0 or Cohort_ind = 1)
                                                     then 'OLD00_no_bureau_pulled'
                                                 else 'AP01_Approved' end                                                       as decision_order_v1,

                                             case
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'ExistingMoneyAccount'
                                                     then 'PS01_Existing_Money_Account'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'NonPermanentResident'
                                                     then 'PS02_NPR'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'SsnCollision'
                                                     then 'PS03_SSN_COLLISION'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason in ('UnderAge', 'UNDER_MINIMUM_AGE')
                                                     then 'PS04_UNDER_AGE'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'PoliticalExposure'
                                                     then 'PS05_POLITICAL_EXPOSURE'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'RedFlagsFailure'
                                                     then 'PS06.1_RED_FLAGS'
                                                 when pre_screen_failures_ind = 1 and
                                                      (decline_reason = 'BlockedAttributesFailure' or
                                                       decline_reason = 'SsnHotlisted') then 'PS06.2_BLOCK_ATTRIBUTES'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason = 'ApplicationMaxDailyExceeded'
                                                     then 'PS07_DAILY_MAX'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason = 'ApplicationMaxWeeklyExceeded'
                                                     then 'PS08_WEEKLY_MAX'
                                                 when pre_screen_failures_ind = 1 and decline_reason is null
                                                     then 'PS09_OTHERS'

                                                 when (credit_frozen = true) then 'HD00_Bureau_frozen'
                                                 when (credit_locked = true and credit_frozen = false)
                                                     then 'HD01_Bureau_lock'
                                                 when (created_datetime is null) and
                                                      (credit_locked = false and credit_frozen = false) and
                                                      bank_acct_exist = 0
                                                     then 'HD02_Bureau_Error_codes'

                                                 -- Watchlist Failure
                                                 when Socure_watch_list_failure = 1 then 'HD03_Watchlist_Failure'

                                                 -- Global SSN Failures
                                                 when kyc_reasoncodes like '%R907%' or kyc_reasoncodes like '%R909%'
                                                     then 'HD04_Global_SSN_Failure'

                                                 -- CIP SSN Check
                                                 when (kyc_reasoncodes like '%R901%'
                                                     OR kyc_reasoncodes like '%R911%'
                                                     OR kyc_reasoncodes like '%R913%'
                                                     OR kyc_reasoncodes like '%R920%'
                                                     OR kyc_reasoncodes like '%R923%'
                                                     OR kyc_reasoncodes like '%R940%'
                                                     OR kyc_reasoncodes like '%R941%'
                                                     OR kyc_reasoncodes like '%R947%'
                                                     OR kyc_reasoncodes like '%R953%'
                                                     or kyc_reasoncodes like '%R954%'
                                                     or kyc_reasoncodes like '%R955%'
                                                     or kyc_reasoncodes like '%R956%')
                                                     and bank_acct_exist = 0
                                                     then 'HD05_CIP_SSN_Failure'

                                                 when (kyc_reasoncodes like '%R901%'
                                                     OR kyc_reasoncodes like '%R911%'
                                                     OR kyc_reasoncodes like '%R913%'
                                                     OR kyc_reasoncodes like '%R920%'
                                                     OR kyc_reasoncodes like '%R923%'
                                                     OR kyc_reasoncodes like '%R940%'
                                                     OR kyc_reasoncodes like '%R941%'
                                                     OR kyc_reasoncodes like '%R947%'
                                                     OR kyc_reasoncodes like '%R953%'
                                                     or kyc_reasoncodes like '%R954%'
                                                     or kyc_reasoncodes like '%R955%'
                                                     or kyc_reasoncodes like '%R956%')
                                                     and (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP02_Socure_CIP_SSN_Approve'

                                                 -- CIP NAme Check
                                                 when (
                                                          kyc_reasoncodes like '%R933%'
                                                              OR kyc_reasoncodes like '%R934%'
                                                              OR kyc_reasoncodes like '%R939%'
                                                          )
                                                     and bank_acct_exist = 0
                                                     then 'HD06_CIP_Name_Failure'

                                                 when (
                                                          kyc_reasoncodes like '%R933%'
                                                              OR kyc_reasoncodes like '%R934%'
                                                              OR kyc_reasoncodes like '%R939%'
                                                          )
                                                     and (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP03_Socure_CIP_Name_Approve'

                                                 -- CIP DOB Check
                                                 when (
                                                          kyc_reasoncodes like '%R922%'
                                                              OR kyc_reasoncodes like '%R903%'
                                                          )
                                                     and bank_acct_exist = 0
                                                     then 'HD07_CIP_DOB_Failure'

                                                 when (
                                                          kyc_reasoncodes like '%R922%'
                                                              OR kyc_reasoncodes like '%R903%'
                                                          )
                                                     and (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP04_Socure_CIP_DOB_Approve'


                                                 -- Socure Global Address Check
                                                 when (
                                                          address_risk_reason_codes like '%R704%'
                                                              OR address_risk_reason_codes like '%R708%'
                                                              OR address_risk_reason_codes like '%R707%'
                                                              OR address_risk_reason_codes like '%R711%'
                                                          )
                                                     and bank_acct_exist = 0
                                                     then 'HD08_Global_Address_fails'

-- Socure Fraud Address Check
                                                 when (
                                                          address_risk_reason_codes like '%R709%'
                                                              OR kyc_reasoncodes like '%R963%'
                                                              OR kyc_reasoncodes like '%R964%'
                                                              OR (CAST(kyc_state_score as decimal(10, 3)) < 0.99
                                                              AND address_risk_reason_codes not like '%I708%')
                                                          )
                                                     and bank_acct_exist = 0
                                                     then 'HD08_Fraud_Address_fails'

                                                 when (
                                                          address_risk_reason_codes like '%R709%'
                                                              OR kyc_reasoncodes like '%R963%'
                                                              OR kyc_reasoncodes like '%R964%'
                                                              OR (CAST(kyc_state_score as decimal(10, 3)) < 0.99
                                                              AND address_risk_reason_codes not like '%I708%')
                                                          )
                                                     and (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP05_Socure_Address_Check_Approve'

-- Socure Fraud Check fails
                                                 when Socure_FraudScore_fail = 1 and bank_acct_exist = 0
                                                     then 'HD09_Socure_Fraud_Score'

                                                 when Socure_FraudScore_fail = 1 and
                                                      (FS12_flag = 0 and Threat_Matrix_sortout = 0) and
                                                      bank_acct_exist = 1
                                                     then 'AP06_Socure_Fraud_Sc_Approve'

--TMX Check

                                                 when international_app = 1 and FS12_flag = 0
                                                     then 'SD01_TMX_international_app'

                                                 when (Threat_Matrix_sortout = 1 and FS12_flag = 0)
                                                     and international_app = 0
                                                     and cast(fraud_score_2 as decimal(10, 3)) <= 0.75
                                                     then 'SD02_TMX_outsort_Auto_Approve'

                                                 when (Threat_Matrix_sortout = 1 and FS12_flag = 0)
                                                     and international_app = 0
                                                     and cast(fraud_score_2 as decimal(10, 3)) > 0.75
                                                     then 'SD03_TMX_outsort_to_Argos'


--FS12 Check
                                                 when (FS12_flag = 1)
                                                     and onboard_restriction = 1
                                                     then 'SD04_FS12_Outsort_for_review'

                                                 when (FS12_flag = 1)
                                                     and onboard_restriction = 0
                                                     and bank_acct_exist = 1
                                                     then 'SD05_FS12_Systematic_Approved'

                                                 when (FS12_flag = 1)
                                                     and onboard_restriction = 0
                                                     and bank_acct_exist = 0
                                                     then 'SD05_FS12_Systematic_Decline'

                                                 when business_credit_pull_id = 0 and (bank_acct_exist = 0 or Cohort_ind = 1)
                                                     then 'OLD00_no_bureau_pulled'
                                                 else 'AP01_Approved' end                                                       as decision_order_v2_122020,

                                             case
                                                 when (fico_score > 850) then 'FICO TEST - Invalid'
                                                 when (fico_score between 300 and 550) then 'FICO TEST - Low FICO'
                                                 when (fico_score between 551 and 850) then 'FICO TEST - High FICO'
                                                 else 'FICO TEST - NULL' end                                                    as fico_test_indicator,
                                             case
                                                 when MONTH(application_created_date) >= MONTH(safe_pii.DATE_OF_BIRTH_pii)
                                                     then YEAR(application_created_date) - YEAR(safe_pii.DATE_OF_BIRTH_pii)
                                                 else YEAR(application_created_date) - YEAR(safe_pii.DATE_OF_BIRTH_pii) - 1 end as APPLICANT_AGE,
                                             case
                                                 when APPLICANT_AGE < 18 then '1. LE 18'
                                                 when 18 <= APPLICANT_AGE and APPLICANT_AGE <= 22 then '2. 18-22'
                                                 when 23 <= APPLICANT_AGE and APPLICANT_AGE <= 27 then '3. 23-27'
                                                 when 28 <= APPLICANT_AGE and APPLICANT_AGE <= 35 then '4. 28-35'
                                                 when 35 <= APPLICANT_AGE and APPLICANT_AGE <= 45 then '5. 36-45'
                                                 when 45 <= APPLICANT_AGE and APPLICANT_AGE <= 55 then '6. 46-55'
                                                 when 55 <= APPLICANT_AGE and APPLICANT_AGE <= 67 then '7. 56-67'
                                                 when APPLICANT_AGE > 67 then '8. 68+'
                                                 else '9: Others' end                                                           as age_grp,


                                             case
                                                 when customer_risk_group in ('RG1', 'RG2') then 'Memeber'
                                                 when customer_risk_group in ('RG5', 'RG4', 'RG3') then 'Non-Memeber'
                                                 else 'Else' end                                                                as Member_nonMember_old,
                                             case
                                                 when ca.cross_sell_product_1_type in ('PL', 'SL', 'WEALTH')
                                                     and ca.cross_sell_product_balance > 10000 then '1: Member-Low Risk'
                                                 when ca.cross_sell_product_1_type in ('PL', 'SL', 'WEALTH')
                                                     then '2: Member-Not Low Risk'
                                                 when customer_risk_group is not null then '3: Non-Member'
                                                 else 'Else' end                                                                as Member_nonMember,

                                             case
                                                 when closed.fraud_closed_ind = 1 then 1
                                                 when closed.fraud_restricted_ind = 1 then 1
                                                 when closed_06242022.fraud_closed_ind = 1 then 1
                                                 when closed_06242022.fraud_restricted_ind = 1 then 1
                                                 else 0
                                                 end                                                                            as fraud_ind,

--        mc.last_touch_channel_group,
--        mc.money_campaign_ind,
--        mc.member_campaign_ind,
                                             case
                                                 when balance.negative_current_account_balance < 0
                                                     then abs(balance.negative_current_account_balance)
                                                 when chgdoff.business_account_id is null then 0
                                                 else chargedoff_amt
                                                 end                                                                            as Chargedoff_amount,
                                             case
                                                 when balance.positive_current_account_balance >= 0
                                                     then positive_current_account_balance
                                                 when balance.positive_current_account_balance is null then 0
                                                 else 0
                                                 end                                                                            as current_account_balance,

                                             case
                                                 when balance.positive_current_account_balance > 0 then 1
                                                 when balance.positive_current_account_balance is null then 0
                                                 else 0
                                                 end                                                                            as funded_ind,


                                             dispute.gross_pc_amount,
                                             dispute.dispute_transactions,
                                             pos.pos_spend_amount,
                                             pos.pos_spend_transactions,

                                             inst_fund.if_amount,
                                             inst_fund.if_transactions,

                                             dd.dd_amount,
                                             dd.dd_transactions,

                                             sd.document_json:decision.ewsCheck.score::STRING                                   AS ewsCheck,
                                             sd.document_json:data.ews.ads::STRING                                              AS accountDefaultScore,
                                             sd.document_json:data.ews.fpfs::STRING                                             AS firstPartyFraudScore,
                                             sd.document_json:data.ews.sharedFraudRecords::STRING                               AS sharedFraudRecords,

                                             ----------------------Ash Update----------------------------------------------------------------------------
--         case when pre_screen_failures_ind=1 and decline_reason='ExistingMoneyAccount' then 'PS01_Existing_Money_Account'
--             when pre_screen_failures_ind=1 and decline_reason='NonPermanentResident' then 'PS02_NPR'
--             when pre_screen_failures_ind=1 and decline_reason='SsnCollision' then 'PS03_SSN_COLLISION'
--             when pre_screen_failures_ind=1 and decline_reason in ('UnderAge','UNDER_MINIMUM_AGE') then 'PS04_UNDER_AGE'
--             when pre_screen_failures_ind=1 and decline_reason='PoliticalExposure' then 'PS05_POLITICAL_EXPOSURE'
--             when pre_screen_failures_ind=1 and decline_reason='RedFlagsFailure' then 'PS06.1_RED_FLAGS'
--             when pre_screen_failures_ind=1 and (decline_reason='BlockedAttributesFailure' or decline_reason='SsnHotlisted') then 'PS06.2_BLOCK_ATTRIBUTES'
--             when pre_screen_failures_ind=1 and decline_reason='ApplicationMaxDailyExceeded' then 'PS07_DAILY_MAX'
--             when pre_screen_failures_ind=1 and decline_reason='ApplicationMaxWeeklyExceeded' then 'PS08_WEEKLY_MAX'
--             when pre_screen_failures_ind=1 and decline_reason is null then 'PS09_OTHERS'
--
--
--
--
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and acq.one_cip_potential_miskeys_group =  'CIP - SSN Failure' then '3.1 CIP - SSN'
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and acq.one_cip_potential_miskeys_group =  'CIP - NAME Failure' then '3.2 CIP - Name'
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and acq.one_cip_potential_miskeys_group =  'CIP - DOB Failure' then '3.3 CIP - DOB'
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and acq.one_cip_potential_miskeys_group =  'CIP - ADDRESS Failure' then '3.3 CIP - Address'
--
--
-- --              when acq.account_owner in ('SoFi Bank', 'Sofi Money')  and acq.one_cip_potential_miskeys_group =  'CIP - SSN Failure' then '3.1 CIP - SSN'
-- --              when acq.account_owner in ('SoFi Bank', 'Sofi Money') and acq.one_cip_potential_miskeys_group =  'CIP - NAME Failure' then '3.2 CIP - Name'
-- --              when acq.account_owner in ('SoFi Bank', 'Sofi Money') and acq.one_cip_potential_miskeys_group =  'CIP - DOB Failure' then '3.3 CIP - DOB'
-- --              when acq.account_owner in ('SoFi Bank', 'Sofi Money') and acq.one_cip_potential_miskeys_group =  'CIP - ADDRESS Failure' then '3.4 CIP - Address'
-- --              when acq.account_owner in ('SMBS Account') and acq.decision_waterfall_07122022 like '%CIP - SSN%' then '3.5 CIP - SSN SMBS'
-- --              when acq.account_owner in ('SMBS Account') and acq.decision_waterfall_07122022 like '%CIP - Address%' then '3.6 CIP - Address SMBS'
-- --              when acq.account_owner in ('SMBS Account') and acq.decision_waterfall_07122022 like '%CIP - Name%' then '3.7 CIP - Name SMBS'
-- --              when acq.account_owner in ('SMBS Account') and acq.decision_waterfall_07122022 like '%CIP - DOB%' then '3.8 CIP - DOB SMBS'
--
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and sdh.RESPONSE_FRAUD_SCORE_CHECK_SCORE not in ('Pass') then '4.1 Fraud - FraudScore'
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and sdh.RESPONSE_FRAUD_SHIELD_12_CHECK_SCORE not in ('Pass') then '4.2 Fraud - FS12'
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and sdh.RESPONSE_THREATMETRIX_CHECK_SCORE not in ('Pass') then '4.3 Fraud - TMX'
--              when (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) and sdh.RESPONSE_BLOCK_LIST_FRAUD_CHECK_SCORE not in ('Pass') then '4.4 Fraud - BlockList'
--             -- when acq.final_application_decision = 'CREATED' then '5.0 Approved'
--             WHEN acq.decline_reason='ExperianFrozen' and (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) then '2.1 Bureau lock or frozen'
--             WHEN acq.decline_reason='ExperianLocked' and (acq.final_application_decision <> 'CREATED' or acq.final_application_decision is null) then '2.1 Bureau lock or frozen'
--              when (created_datetime is null)  and (credit_locked = false and credit_frozen = false) and bank_acct_exist=0
--
--              then 'HD02_Bureau_Error_codes'
--
--             else '5.0 Approved'
--         end as simplified_decision_order_3_21,

                                             case
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'ExistingMoneyAccount'
                                                     then 'PS01_Existing_Money_Account'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'NonPermanentResident'
                                                     then 'PS02_NPR'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'SsnCollision'
                                                     then 'PS03_SSN_COLLISION'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason in ('UnderAge', 'UNDER_MINIMUM_AGE')
                                                     then 'PS04_UNDER_AGE'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'PoliticalExposure'
                                                     then 'PS05_POLITICAL_EXPOSURE'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'RedFlagsFailure'
                                                     then 'PS06.1_RED_FLAGS'
                                                 when pre_screen_failures_ind = 1 and
                                                      (decline_reason = 'BlockedAttributesFailure' or
                                                       decline_reason = 'SsnHotlisted') then 'PS06.2_BLOCK_ATTRIBUTES'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason = 'ApplicationMaxDailyExceeded'
                                                     then 'PS07_DAILY_MAX'
                                                 when pre_screen_failures_ind = 1 and
                                                      decline_reason = 'ApplicationMaxWeeklyExceeded'
                                                     then 'PS08_WEEKLY_MAX'
                                                 when pre_screen_failures_ind = 1 and decline_reason = 'OverusedPhoneNumber'
                                                     then 'PS09_OverUsed_Phone'
                                                 when pre_screen_failures_ind = 1 and decline_reason is null
                                                     then 'PS09_OTHERS'

                                                 when acq.one_cip_potential_miskeys_group = 'CIP - SSN Failure'
                                                     then '3.1 CIP - SSN'
                                                 when acq.one_cip_potential_miskeys_group = 'CIP - NAME Failure'
                                                     then '3.2 CIP - Name'
                                                 when acq.one_cip_potential_miskeys_group = 'CIP - DOB Failure'
                                                     then '3.3 CIP - DOB'
                                                 when acq.one_cip_potential_miskeys_group = 'CIP - ADDRESS Failure'
                                                     then '3.3 CIP - Address'

                                                 when final_application_decision <> 'CREATED' and ewsCheck = 'Hard Decline'
                                                     then '3.4 EWS'

                                                 when sdh.RESPONSE_FRAUD_SCORE_CHECK_SCORE not in ('Pass')
                                                     then '4.1 Fraud - FraudScore'
                                                 when sdh.RESPONSE_FRAUD_SHIELD_12_CHECK_SCORE not in ('Pass')
                                                     then '4.2 Fraud - FS12'
                                                 when sdh.RESPONSE_THREATMETRIX_CHECK_SCORE not in ('Pass')
                                                     then '4.3 Fraud - TMX'
                                                 when sdh.RESPONSE_BLOCK_LIST_FRAUD_CHECK_SCORE not in ('Pass')
                                                     then '4.4 Fraud - BlockList'
                                                 when sdh.RESPONSE_OVERALL_FRAUD_SCORE not in ('Pass')
                                                     then '4.5 Fraud - Other'


                                                 -- when (a.final_application_decision <> 'CREATED' or a.final_application_decision is null) and sh.RESPONSE_FRAUD_SCORE_CHECK_SCORE not in ('Pass') then '4.1 Fraud - FraudScore'
                                                 -- when (a.final_application_decision <> 'CREATED' or a.final_application_decision is null) and sh.RESPONSE_FRAUD_SHIELD_12_CHECK_SCORE not in ('Pass') then '4.2 Fraud - FS12'
                                                 -- when (a.final_application_decision <> 'CREATED' or a.final_application_decision is null) and sh.RESPONSE_THREATMETRIX_CHECK_SCORE not in ('Pass') then '4.3 Fraud - TMX'
                                                 -- when (a.final_application_decision <> 'CREATED' or a.final_application_decision is null) and sh.RESPONSE_BLOCK_LIST_FRAUD_CHECK_SCORE not in ('Pass') then '4.4 Fraud - BlockList'
                                                 -- when (a.final_application_decision <> 'CREATED' or a.final_application_decision is null) and sh.RESPONSE_OVERALL_FRAUD_SCORE not in ('Pass') then '4.4 Fraud - Other'

--                                                  when (credit_frozen = true) then '2.1 Bureau lock or frozen'
--                                                  when (credit_locked = true) then '2.1 Bureau lock or frozen'
                                                 when (created_datetime is null) and
                                                      (credit_locked = false and credit_frozen = false) and
                                                      bank_acct_exist = 0
                                                     then 'HD02_Bureau_Error_codes'

                                                 when acq.final_application_decision = 'DELETED'
                                                     then '5.0 Application Deleted'

                                                 else '6.0 Approved'
                                                 end                                                                            as simplified_decision_order_3_21,

                                             case when dd.user_id is not null then 1 else 0 end                                 as dd_indicator,

                                             --case when ca.user_id is not null and dates.date_id<=to_char(acq.application_created_date, 'YYYYMMDD')::integer then ca.cross_sell_product_1_type else 'NA' end as applicant_product_distri

                                             cd.csm_onboarded_date,
                                             rd.relay_onboarded_date,
                                             coalesce(itin.ITIN_ind, 'false')                                                   as ITIN_ind,
                                             case
                                                 when xb.FIRST_USER_ID is not null and
                                                      xb.first_product_type = 'Relay' and
                                                      ue.FIRST_CSM_DATE <
                                                      COALESCE(ue.FIRST_CONNECTION_DATE, DATE('9999-12-31')) then 'CSM'
                                                 when xb.FIRST_USER_ID is not null and xb.first_product_type <> 'MONEY'
                                                     then xb.first_product_type
                                                 else 'NA'
                                                 end                                                                            as applicant_product_distri,

                                             coalesce(idt.id_theft_ind, r.redflag_idt_ind, 0)                                   as id_theft_ind,
                                             sdh.RESPONSE_OVERALL_FRAUD_SCORE,
                                             sdh.RESPONSE_FRAUD_SCORE_CHECK_SCORE,
                                             sdh.RESPONSE_FRAUD_SHIELD_12_CHECK_SCORE,
                                             sdh.RESPONSE_THREATMETRIX_CHECK_SCORE,
                                             sdh.RESPONSE_BLOCK_LIST_FRAUD_CHECK_SCORE,
                                             sdh.RESPONSE_OVERLAY_FRAUD_SCORE,
                                             sdh.sigma_custom_score,

                                             case
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) >= 0 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.10
                                                     then '1: [0.00-0.10]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.10 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.20
                                                     then '2: (0.10-0.20]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.20 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.30
                                                     then '3: (0.20-0.30]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.30 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.40
                                                     then '4: (0.30-0.40]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.40 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.50
                                                     then '5: (0.40-0.50]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.50 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.60
                                                     then '6: (0.50-0.60]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.60 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.70
                                                     then '7: (0.60-0.70]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.70 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.80
                                                     then '8: (0.70-0.80]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.80 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 0.90
                                                     then '9: (0.80-0.90]'
                                                 when cast(sdh.sigma_custom_score as decimal(10, 3)) > 0.90 and
                                                      cast(sdh.sigma_custom_score as decimal(10, 3)) <= 1.00
                                                     then '10: (0.90-1.00]'
                                                 when sdh.sigma_custom_score is null
                                                     then 'null'
                                                 else 'Other'
                                                 end                                                                            as Sigma_GRP_custom,
                                             case
                                                 when ppf.referral_chain_velocity is null then 'No Referral'
                                                 else ppf.referral_chain_velocity end                                           as referral_chain_velocity,
                                             ppf.avg_tenure_of_promoters_range
                             from Acq_data_v1 acq
                                      left join customer_aggregate ca on ca.user_id = acq.BUSINESS_USER_ID
                                      left join CSM_data cd on cd.user_id = acq.BUSINESS_USER_ID
                                      left join relay_data rd on rd.user_id = acq.BUSINESS_USER_ID
                                      left join TDM_RISK_MGMT_HUB.summarized.rr_dates dates
                                                on dates.calendar_date = ca.cross_sell_product_open_date
                                      left join closed_accounts as closed on acq.BUSINESS_USER_ID = closed.closed_uid
                                      left join closed_accounts_06242022 as closed_06242022
                                                on acq.BUSINESS_USER_ID = closed_06242022.USER_ID and
                                                   acq.bank_acct_exist = 1
                                      left join chargedoff_accounts chgdoff
                                                on acq.hased_business_account_id = chgdoff.business_account_id
                                      left join account_balance balance on acq.hased_business_account_id =
                                                                           balance.max_business_account_id and
                                                                           acq.BUSINESS_USER_ID = balance.user_id
                                      left join gross_dispute dispute
                                                on acq.hased_business_account_id = dispute.business_account_id
                                      left join pos_spend pos
                                                on acq.hased_business_account_id = pos.business_account_id
                                      left join instant_funding inst_fund
                                                on acq.hased_business_account_id = inst_fund.business_account_id
                                      left join marketing_channel mc on mc.party_id = acq.BUSINESS_USER_ID
                                      left join TDM_MEMBER.MODELED.XBUY_OFFICIAL_REPORT xb
                                                on xb.FIRST_USER_ID = acq.BUSINESS_USER_ID and xsell_product_sequence = 1
                                      left join TDM_RELAY.CLEANSED.DB_USER_EVENTS ue on xb.FIRST_USER_ID = ue.user_id
                                      left join direct_deposit as dd
                                                on acq.BUSINESS_USER_ID = dd.user_id and acq.bank_acct_exist = 1
                                 --    left join safe_data as sd on cast(acq.BUSINESS_ACCOUNT_APPLICATION_ID as varchar)=cast(sd.appId as varchar)
                                      left join TDM_RISK_MGMT_HUB.MODELED.SAFE_DOCUMENT_HISTORY sdh
                                                on sdh.business_application_id = acq.BUSINESS_ACCOUNT_APPLICATION_ID and
                                                   sdh.METADATA_PRODUCT_TYPE = 'MONEY'
                                      left join tdm_risk.cleansed.safe_document sd
                                                on acq.BUSINESS_ACCOUNT_APPLICATION_ID = parse_json(sd.document):meta:params:appId
                                                    and sd.document_type = 'SAFE_DECISION_RESPONSE'
                                                    AND DATE(sd.created_dt) >= '2025-07-01'
                                                    AND sd.document_json:meta.params.strategy.requestingProd::STRING =
                                                        'MONEY'
                                      left join ID_Theft idt on idt.user_id_id_theft = acq.BUSINESS_USER_ID
                                      left join (Select party_id, 1 as redflag_idt_ind
                                                 from TDM_RISK.CLEANSED.RED_FLAG
                                                 where STATUS = 'CONFIRMED'
                                                   and category in ('THIRD_PARTY', 'IDENTITY_THEFT')
                                                 qualify row_number() over (partition by PARTY_ID order by CREATED_DT desc) = 1) r
                                                on acq.BUSINESS_USER_ID = r.party_id
                                      left join safe_pii
                                                on safe_pii.PARTY_ID = acq.BUSINESS_USER_ID
                                      left join itin on acq.business_user_id = itin.ITIN_PARTY_ID
                                      left join prospect_promoter_final ppf
                                                on acq.BUSINESS_USER_ID = ppf.PROSPECT_PARTY_ID),
--
     Acq_data_v2 as (
         (select *
          from (select *,
--        rank() over (partition by
--                                     order by  bapp.initial_decision_date desc  ) as last_app,

                       row_number() over (partition by BUSINESS_ACCOUNT_APPLICATION_ID order by BUSINESS_ACCOUNT_APPLICATION_ID asc) as rowNum
                from Acq_data_v2_initial) as foo
          where rowNum = 1))

--SELECT 190945
-- final as (
SELECT (CURRENT_TIMESTAMP - interval '4 hour') as "refresh_time"
     , o.*
     , ad.calendar_date                        as "appdate"
FROM (select distinct Appmonth                                                                          as "appmonth",
                      AppWeek                                                                           as "AppWeek",
                      appDate                                                                           as "appdate_id",
                      account_owner                                                                     as "account_owner",
                      APPLICANT_AGE                                                                     as "applicant_age",
                      age_grp                                                                           as "age_grp",
                      applicant_group_socure_scores                                                     as "applicant_group_socure_scores",
                      citizenship                                                                       as "citizenship",
                      decline_reason                                                                    as "decline_reason",
                      decision_order                                                                    as "decision_order",
                      decision_order_v1                                                                 as "decision_order_v1",
                      decision_order_v2_122020                                                          as "decision_order_v2_122020",
                      device_channel                                                                    as "device_channel",
                      device_channel_v2                                                                 as "device_channel_v2",
                      applicant_product_distri                                                          as "applicant_product_distri",
                      applicant_type                                                                    as "applicant_type",
                      Cohort_ind                                                                        as "cohort_ind",
                      COHORT_NAME,
                      RESPONSE_OVERALL_FRAUD_SCORE,
                      RESPONSE_FRAUD_SCORE_CHECK_SCORE,
                      RESPONSE_FRAUD_SHIELD_12_CHECK_SCORE,
                      RESPONSE_THREATMETRIX_CHECK_SCORE,
                      RESPONSE_BLOCK_LIST_FRAUD_CHECK_SCORE,
                      RESPONSE_OVERLAY_FRAUD_SCORE,
                      fraud_ind                                                                         as "fraud_ind",
                      ACCOUNT_RESTRICTED_IND                                                            as "account_restricted_ind",
                      onboard_restriction                                                               as "onboard_restriction",
                      Threat_Matrix_sortout                                                             as "threat_matrix_sortout",
                      bank_acct_exist                                                                   as "bank_acct_exist",
                      FICO_GRP                                                                          as "FICO_GRP",
                      KYC_hard_declines                                                                 as "kyc_hard_declines",
                      --FS01_02_03_flag,
                      FS12_flag                                                                         as "fs12_flag",
                      Sigma_GRP                                                                         as "sigma_grp",
                      Sigma_GRP_V4                                                                      as "sigma_grp_V4",
                      Sigma_GRP_custom,
                      Socure_Synthetic_Score_GRP                                                        as "socure_synthetic_score_grp",
                      Socure_EmailScore_GRP                                                             as "socure_emailscore_grp",
                      Socure_PhoneScore_GRP                                                             as "socure_phonescore_grp",
                      Socure_Name_DOB_SSN_Fail                                                          as "Socure_Name_DOB_SSN_Fail",
                      Address_failure                                                                   as "address_failure",
                      Socure_watch_list_failure                                                         as "Socure_watch_list_failure",
                      Socure_FraudScore_fail                                                            as "Socure_FraudScore_fail",
                      fraud_Score_decision_order_june2022                                               as "fraud_Score_decision_order",
                      credit_locked                                                                     as "credit_locked",
                      credit_frozen                                                                     as "credit_frozen",
                      application_status                                                                as "application_status",
                      account_offer_type                                                                as "account_offer_type",
                      Threat_matrix_GRP                                                                 as "threat_matrix_grp",
                      customer_risk_group_updated                                                       as "customer_risk_group",
                      Member_nonMember                                                                  as "member_nonmember",
                      name_phone_correlation_GRP                                                        as "name_phone_correlation_grp",
                      name_email_correlation_GRP                                                        as "name_email_correlation_grp",
                      name_address_correlation_GRP                                                      as "name_address_correlation_grp",
                      id_theft_ind                                                                      as ID_Theft_Indicator,
                      last_touch_channel_group,
                      TRY_TO_NUMBER(accountDefaultScore)                                                as accountDefaultScore,
                      TRY_TO_NUMBER(firstPartyFraudScore)                                               as firstPartyFraudScore,
                      ewsCheck,
                      money_campaign_ind,
                      member_campaign_ind,
                      Device_geo_Spoofing,
                      applicant_group_socure_scores_v2,
                      decision_waterfall_07122022,
                      quarter_and_year,
                      --IF_eligiblity,
                      applicant_group_socure_reasoncode_v1,
                      good_address_indicator,
                      veriff_approved,
                      funded_ind,
                      ITIN_ind,
                      simplified_decision_order_3_21,
                      email_risk_reason_codes,
                      phone_risk_reason_codes,
                      business_user_id,
                      referral_chain_velocity,
                      avg_tenure_of_promoters_range,
                      case when length(kyc_reasoncodes) > 0 then 1 else 0 end                           as "kyc_call_ind",
                      case when length(phone_risk_reason_codes) > 0 then 1 else 0 end                   as "phone_risk_call_ind",
                      case when length(email_risk_reason_codes) > 0 then 1 else 0 end                   as "email_risk_call_ind",
                      case when length(address_risk_reason_codes) > 0 then 1 else 0 end                 as "address_risk_call_ind",
                      -- case when length(social_reason_codes)>0 and length(watchlist_reason_codes)>0 then 1 else 0 end as "social_watchlist_risk_call_ind",
                      count(1)                                                                          as "applications",
                      sum(Chargedoff_amount)                                                            as Chargedoff_amount,
                      sum(current_account_balance)                                                      as current_account_balance,
                      sum(gross_pc_amount)                                                              as gross_pc_amount,
                      sum(dispute_transactions)                                                         as dispute_transactions,
                      sum(pos_spend_amount)                                                             as pos_spend_amount,
                      sum(pos_spend_transactions)                                                       as pos_spend_transactions,
                      sum(if_amount)                                                                    as if_amount,
                      sum(if_transactions)                                                              as if_transactions,
                      sum(dd_amount)                                                                    as dd_amount,
                      sum(dd_transactions)                                                              as dd_transaction,
                      sum(dd_indicator)                                                                 as dd_indicator,
                      sum(case when fico_score >= 300 and fico_score <= 850 then 1 else 0 end)          as "valid_fico_cnts",
                      sum(case when fico_score >= 300 and fico_score <= 850 then fico_score else 0 end) as "valid_fico_sum",
                      sum(case
                              when cast(fraud_score_2 as decimal(10, 3)) is not null and
                                   cast(fraud_score_2 as decimal(10, 3)) >= 0 and
                                   cast(fraud_score_2 as decimal(10, 3)) <= 1 then 1
                              else 0 end)                                                               as "valid_sigma_cnts",
                      sum(case
                              when cast(fraud_score_2 as decimal(10, 3)) is not null and
                                   cast(fraud_score_2 as decimal(10, 3)) >= 0 and
                                   cast(fraud_score_2 as decimal(10, 3)) <= 1
                                  then cast(fraud_score_2 as decimal(10, 3))
                              else 0 end)                                                               as "valid_sigma_sum",
                      sum(case
                              when tm_score is not null and tm_score >= -100000 and tm_score <= 100000 then 1
                              else 0 end)                                                               as "valid_tmscore_cnts",
                      sum(case
                              when tm_score is not null and tm_score >= -100000 and tm_score <= 100000
                                  then tm_score
                              else 0 end)                                                               as "valid_tmscore_sum",
                      sum(case
                              when kyc_reasoncodes like '%R907%' or kyc_reasoncodes like '%R909%'
                                  then 1
                              else 0 end)                                                               as "kyc_deceased_ssn_cnts",
                      sum(case when kyc_reasoncodes like '%R911%' then 1 else 0 end)                    as "kyc_age_le_ssndate_cnts",
                      sum(case
                              when kyc_reasoncodes like '%R704%' or kyc_reasoncodes like '%R932%'
                                  then 1
                              else 0 end)                                                               as "kyc_jail_addr_cnts",
                      sum(case
                              when kyc_reasoncodes like '%R901%' or kyc_reasoncodes like '%R913%'
                                  then 1
                              else 0 end)                                                               as "kyc_invalid_ssn_cnts",
                      sum(case when kyc_reasoncodes like '%R941%' then 1 else 0 end)                    as "kyc_ssn_diff_na_cnts",
                      sum(case when kyc_reasoncodes like '%R947%' then 1 else 0 end)                    as "kyc_ssn_notprim_cnts",
                      sum(case when kyc_reasoncodes like '%R953%' then 1 else 0 end)                    as "kyc_ssn_random_cnts",
                      sum(case when kyc_reasoncodes like '%R955%' then 1 else 0 end)                    as "kyc_ssn_multi_id_cnts",
                      sum(case when kyc_reasoncodes like '%R956%' then 1 else 0 end)                    as "kyc_multi_ssn_app_cnts",
                      sum(case
                              when kyc_reasoncodes like '%I902%' or kyc_reasoncodes like '%I903%'
                                  or kyc_reasoncodes like '%I904%' or kyc_reasoncodes like '%I906%'
                                  then 1
                              else 0 end)                                                               as "kyc_miss_nas_dob_cnts",
                      sum(Address_failure)                                                              as "cip_address_fail_cnts",
                      sum(case when kyc_reasoncodes like '%I909%' then 1 else 0 end)                    as "cip_name_fail_cnts",
                      sum(case
                              when kyc_reasoncodes like '%R903%' or kyc_reasoncodes like '%R922%'
                                  or kyc_reasoncodes like '%R946%'
                                  then 1
                              else 0 end)                                                               as "cip_dob_fail_cnts",
                      sum(case
                              when kyc_reasoncodes like '%R920%' or kyc_reasoncodes like '%R923%'
                                  or kyc_reasoncodes like '%R933%' or kyc_reasoncodes like '%R939%' or
                                   kyc_reasoncodes like '%R954%'
                                  then 1
                              else 0 end)                                                               as "cip_ssn_fail_cnts",
                      sum(case when watchlist_reason_codes like '%R106%' then 1 else 0 end)             as "backlist_r106_counts",
--                 sum( case when social_reason_codes  like '%R128%'  then 1 else 0 end) as "socialrisk_r128_counts",
--                 sum( case when social_reason_codes  like '%R129%'  then 1 else 0 end) as "socialrisk_r129_counts",
--                 sum( case when social_reason_codes  like '%R130%'  then 1 else 0 end) as "socialrisk_r130_counts",
--                 sum( case when social_reason_codes  like '%R131%'  then 1 else 0 end) as "socialrisk_r131_counts",
                      sum(case when watchlist_reason_codes like '%R186%' then 1 else 0 end)             as "watchlist_r186_counts",
                      sum(case when watchlist_reason_codes like '%R187%' then 1 else 0 end)             as "watchlist_r187_counts",
                      sum(case when watchlist_reason_codes like '%R188%' then 1 else 0 end)             as "watchlist_r188_counts",
                      sum(case when kyc_reasoncodes like '%R350%' then 1 else 0 end)                    as "dobrisk_r350_counts",
                      sum(case when email_risk_reason_codes like '%R520%' then 1 else 0 end)            as "emailrisk_r520_counts",
                      sum(case when email_risk_reason_codes like '%R551%' then 1 else 0 end)            as "emailrisk_r551_counts",
                      sum(case when email_risk_reason_codes like '%R552%' then 1 else 0 end)            as "emailrisk_r552_counts",
                      sum(case when email_risk_reason_codes like '%R557%' then 1 else 0 end)            as "emailrisk_r557_counts",
                      sum(case when email_risk_reason_codes like '%email & phone%' then 1 else 0 end)   as "emailrisk_r558_counts",
                      sum(case when email_risk_reason_codes like '%R559%' then 1 else 0 end)            as "emailrisk_r559_counts",
                      sum(case when email_risk_reason_codes like '%R561%' then 1 else 0 end)            as "emailrisk_r561_counts",
                      sum(case when email_risk_reason_codes like '%R562%' then 1 else 0 end)            as "emailrisk_r562_counts",
                      sum(case when phone_risk_reason_codes like '%R601%' then 1 else 0 end)            as "phoneip_risk_r601_counts",
                      sum(case when phone_risk_reason_codes like '%R602%' then 1 else 0 end)            as "phoneip_risk_r602_counts",
                      sum(case when phone_risk_reason_codes like '%R603%' then 1 else 0 end)            as "phoneip_risk_r603_counts",
                      sum(case when phone_risk_reason_codes like '%R604%' then 1 else 0 end)            as "phoneip_risk_r604_counts",
                      sum(case when phone_risk_reason_codes like '%R605%' then 1 else 0 end)            as "phoneip_risk_r605_counts",
                      sum(case when phone_risk_reason_codes like '%R606%' then 1 else 0 end)            as "phoneip_risk_r606_counts",
                      sum(case when phone_risk_reason_codes like '%R607%' then 1 else 0 end)            as "phoneip_risk_r607_counts",
                      sum(case when phone_risk_reason_codes like '%R608%' then 1 else 0 end)            as "phoneip_risk_r608_counts",
                      sum(case when phone_risk_reason_codes like '%R609%' then 1 else 0 end)            as "phoneip_risk_r609_counts",
                      sum(case when fraud_reason_codes like '%R610%' then 1 else 0 end)                 as "phoneip_risk_r610_counts",
                      sum(case when phone_risk_reason_codes like '%R611%' then 1 else 0 end)            as "phoneip_risk_r611_counts",
                      sum(case when phone_risk_reason_codes like '%R613%' then 1 else 0 end)            as "phoneip_risk_r613_counts",
                      sum(case when phone_risk_reason_codes like '%R614%' then 1 else 0 end)            as "phoneip_risk_r614_counts",
                      sum(case when phone_risk_reason_codes like '%R615%' then 1 else 0 end)            as "phoneip_risk_r615_counts",
                      sum(case when phone_risk_reason_codes like '%R616%' then 1 else 0 end)            as "phoneip_risk_r616_counts",
                      sum(case when phone_risk_reason_codes like '%R617%' then 1 else 0 end)            as "phoneip_risk_r617_counts",
                      sum(case when phone_risk_reason_codes like '%R618%' then 1 else 0 end)            as "phoneip_risk_r618_counts",
                      sum(case when phone_risk_reason_codes like '%R619%' then 1 else 0 end)            as "phoneip_risk_r619_counts",
                      sum(case when phone_risk_reason_codes like '%R620%' then 1 else 0 end)            as "phoneip_risk_r620_counts",
                      sum(case when phone_risk_reason_codes like '%R621%' then 1 else 0 end)            as "phoneip_risk_r621_counts",
                      sum(case when address_risk_reason_codes like '%R701%' then 1 else 0 end)          as "addrrisk_r701_counts",
                      sum(case when address_risk_reason_codes like '%R703%' then 1 else 0 end)          as "addrrisk_r703_counts",
                      sum(case when address_risk_reason_codes like '%R704%' then 1 else 0 end)          as "addrrisk_r704_counts",
                      sum(case when address_risk_reason_codes like '%R705%' then 1 else 0 end)          as "addrrisk_r705_counts",
                      sum(case when address_risk_reason_codes like '%R707%' then 1 else 0 end)          as "addrrisk_r707_counts",
                      sum(case when address_risk_reason_codes like '%R708%' then 1 else 0 end)          as "addrrisk_r708_counts",
                      sum(case when address_risk_reason_codes like '%R709%' then 1 else 0 end)          as "addrrisk_r709_counts",
                      sum(case when address_risk_reason_codes like '%R720%' then 1 else 0 end)          as "addrrisk_r720_counts",
                      sum(case when kyc_reasoncodes like '%R901%' then 1 else 0 end)                    as "kycrisk_r901_counts",
                      sum(case when kyc_reasoncodes like '%R902%' then 1 else 0 end)                    as "kycrisk_r902_counts",
                      sum(case when kyc_reasoncodes like '%R903%' then 1 else 0 end)                    as "kycrisk_r903_counts",
                      sum(case when kyc_reasoncodes like '%R904%' then 1 else 0 end)                    as "kycrisk_r904_counts",
                      sum(case when kyc_reasoncodes like '%R905%' then 1 else 0 end)                    as "kycrisk_r905_counts",
                      sum(case when kyc_reasoncodes like '%R906%' then 1 else 0 end)                    as "kycrisk_r906_counts",
                      sum(case when kyc_reasoncodes like '%R907%' then 1 else 0 end)                    as "kycrisk_r907_counts",
                      sum(case when kyc_reasoncodes like '%R908%' then 1 else 0 end)                    as "kycrisk_r908_counts",
                      sum(case when kyc_reasoncodes like '%R909%' then 1 else 0 end)                    as "kycrisk_r909_counts",
                      sum(case when kyc_reasoncodes like '%R911%' then 1 else 0 end)                    as "kycrisk_r911_counts",
                      sum(case when kyc_reasoncodes like '%R912%' then 1 else 0 end)                    as "kycrisk_r912_counts",
                      sum(case when kyc_reasoncodes like '%R913%' then 1 else 0 end)                    as "kycrisk_r913_counts",
                      sum(case when kyc_reasoncodes like '%R914%' then 1 else 0 end)                    as "kycrisk_r914_counts",
                      sum(case when kyc_reasoncodes like '%R915%' then 1 else 0 end)                    as "kycrisk_r915_counts",
                      sum(case when kyc_reasoncodes like '%R916%' then 1 else 0 end)                    as "kycrisk_r916_counts",
                      sum(case when kyc_reasoncodes like '%R917%' then 1 else 0 end)                    as "kycrisk_r917_counts",
                      sum(case when kyc_reasoncodes like '%R918%' then 1 else 0 end)                    as "kycrisk_r918_counts",
                      sum(case when kyc_reasoncodes like '%R919%' then 1 else 0 end)                    as "kycrisk_r919_counts",
                      sum(case when kyc_reasoncodes like '%R920%' then 1 else 0 end)                    as "kycrisk_r920_counts",
                      sum(case when kyc_reasoncodes like '%R921%' then 1 else 0 end)                    as "kycrisk_r921_counts",
                      sum(case when kyc_reasoncodes like '%R922%' then 1 else 0 end)                    as "kycrisk_r922_counts",
                      sum(case when kyc_reasoncodes like '%R923%' then 1 else 0 end)                    as "kycrisk_r923_counts",
                      sum(case when kyc_reasoncodes like '%R924%' then 1 else 0 end)                    as "kycrisk_r924_counts",
                      sum(case when kyc_reasoncodes like '%R925%' then 1 else 0 end)                    as "kycrisk_r925_counts",
                      sum(case when kyc_reasoncodes like '%R926%' then 1 else 0 end)                    as "kycrisk_r926_counts",
                      sum(case when kyc_reasoncodes like '%R927%' then 1 else 0 end)                    as "kycrisk_r927_counts",
                      sum(case when kyc_reasoncodes like '%R928%' then 1 else 0 end)                    as "kycrisk_r928_counts",
                      sum(case when kyc_reasoncodes like '%R929%' then 1 else 0 end)                    as "kycrisk_r929_counts",
                      sum(case when kyc_reasoncodes like '%R930%' then 1 else 0 end)                    as "kycrisk_r930_counts",
                      sum(case when kyc_reasoncodes like '%R931%' then 1 else 0 end)                    as "kycrisk_r931_counts",
                      sum(case when kyc_reasoncodes like '%R932%' then 1 else 0 end)                    as "kycrisk_r932_counts",
                      sum(case when kyc_reasoncodes like '%R933%' then 1 else 0 end)                    as "kycrisk_r933_counts",
                      sum(case when kyc_reasoncodes like '%R934%' then 1 else 0 end)                    as "kycrisk_r934_counts",
                      sum(case when kyc_reasoncodes like '%R935%' then 1 else 0 end)                    as "kycrisk_r935_counts",
                      sum(case when kyc_reasoncodes like '%R936%' then 1 else 0 end)                    as "kycrisk_r936_counts",
                      sum(case when kyc_reasoncodes like '%R937%' then 1 else 0 end)                    as "kycrisk_r937_counts",
                      sum(case when kyc_reasoncodes like '%R938%' then 1 else 0 end)                    as "kycrisk_r938_counts",
                      sum(case when kyc_reasoncodes like '%R939%' then 1 else 0 end)                    as "kycrisk_r939_counts",
                      sum(case when kyc_reasoncodes like '%R940%' then 1 else 0 end)                    as "kycrisk_r940_counts",
                      sum(case when kyc_reasoncodes like '%R941%' then 1 else 0 end)                    as "kycrisk_r941_counts",
                      sum(case when kyc_reasoncodes like '%R942%' then 1 else 0 end)                    as "kycrisk_r942_counts",
                      sum(case when kyc_reasoncodes like '%R943%' then 1 else 0 end)                    as "kycrisk_r943_counts",
                      sum(case when kyc_reasoncodes like '%R944%' then 1 else 0 end)                    as "kycrisk_r944_counts",
                      sum(case when kyc_reasoncodes like '%R945%' then 1 else 0 end)                    as "kycrisk_r945_counts",
                      sum(case when kyc_reasoncodes like '%R946%' then 1 else 0 end)                    as "kycrisk_r946_counts",
                      sum(case when kyc_reasoncodes like '%R947%' then 1 else 0 end)                    as "kycrisk_r947_counts",
                      sum(case when kyc_reasoncodes like '%R948%' then 1 else 0 end)                    as "kycrisk_r948_counts",
                      sum(case when kyc_reasoncodes like '%R949%' then 1 else 0 end)                    as "kycrisk_r949_counts",
                      sum(case when kyc_reasoncodes like '%R950%' then 1 else 0 end)                    as "kycrisk_r950_counts",
                      sum(case when kyc_reasoncodes like '%R951%' then 1 else 0 end)                    as "kycrisk_r951_counts",
                      sum(case when kyc_reasoncodes like '%R952%' then 1 else 0 end)                    as "kycrisk_r952_counts",
                      sum(case when kyc_reasoncodes like '%R953%' then 1 else 0 end)                    as "kycrisk_r953_counts",
                      sum(case when kyc_reasoncodes like '%R954%' then 1 else 0 end)                    as "kycrisk_r954_counts",
                      sum(case when kyc_reasoncodes like '%R955%' then 1 else 0 end)                    as "kycrisk_r955_counts",
                      sum(case when kyc_reasoncodes like '%R956%' then 1 else 0 end)                    as "kycrisk_r956_counts",
                      sum(case when kyc_reasoncodes like '%R957%' then 1 else 0 end)                    as "kycrisk_r957_counts",
                      sum(case when kyc_reasoncodes like '%R958%' then 1 else 0 end)                    as "kycrisk_r958_counts",
                      sum(case when kyc_reasoncodes like '%R959%' then 1 else 0 end)                    as "kycrisk_r959_counts",
                      sum(case when kyc_reasoncodes like '%R960%' then 1 else 0 end)                    as "kycrisk_r960_counts",
                      sum(case when kyc_reasoncodes like '%R961%' then 1 else 0 end)                    as "kycrisk_r961_counts",
                      sum(case when kyc_reasoncodes like '%R962%' then 1 else 0 end)                    as "kycrisk_r962_counts",
                      sum(case when kyc_reasoncodes like '%R963%' then 1 else 0 end)                    as "kycrisk_r963_counts",
                      sum(case when kyc_reasoncodes like '%R964%' then 1 else 0 end)                    as "kycrisk_r964_counts",
                      sum(case when kyc_reasoncodes like '%R965%' then 1 else 0 end)                    as "kycrisk_r965_counts",
                      sum(case when kyc_reasoncodes like '%R966%' then 1 else 0 end)                    as "kycrisk_r966_counts",
                      sum(case when kyc_reasoncodes like '%R967%' then 1 else 0 end)                    as "kycrisk_r967_counts",
                      sum(case when kyc_reasoncodes like '%R968%' then 1 else 0 end)                    as "kycrisk_r968_counts",
                      sum(case when kyc_reasoncodes like '%R969%' then 1 else 0 end)                    as "kycrisk_r969_counts",
                      sum(case when kyc_reasoncodes like '%R970%' then 1 else 0 end)                    as "kycrisk_r970_counts",
                      sum(case when kyc_reasoncodes like '%R971%' then 1 else 0 end)                    as "kycrisk_r971_counts",
                      sum(case when kyc_reasoncodes like '%R972%' then 1 else 0 end)                    as "kycrisk_r972_counts",
                      sum(case when kyc_reasoncodes like '%R973%' then 1 else 0 end)                    as "kycrisk_r973_counts"
      from Acq_data_v2
--             where to_date(to_char(application_created_date, '99999999'),'YYYYMMDD') >= '20190101'
      where application_created_date >= '2019-01-01'
      --and account_owner ='SMBS Account'
      group by Appmonth,
               AppWeek,
               AppDate,
               account_owner,
               applicant_age,
               age_grp,
               applicant_group_socure_scores,
               citizenship,
               decline_reason,
               decision_order,
               decision_order_v1,
               decision_order_v2_122020,
               device_channel,
               device_channel_v2,
               applicant_product_distri,
               applicant_type,
               Cohort_ind,
               cohort_name,
               RESPONSE_OVERALL_FRAUD_SCORE,
               RESPONSE_FRAUD_SCORE_CHECK_SCORE,
               RESPONSE_FRAUD_SHIELD_12_CHECK_SCORE,
               RESPONSE_THREATMETRIX_CHECK_SCORE,
               RESPONSE_BLOCK_LIST_FRAUD_CHECK_SCORE,
               RESPONSE_OVERLAY_FRAUD_SCORE,
               fraud_ind,
               account_restricted_ind,
               onboard_restriction,
               Threat_Matrix_sortout,
               bank_acct_exist,
               FICO_GRP,
               KYC_hard_declines,
               --FS01_02_03_flag,
               FS12_flag,
               Sigma_GRP,
               Sigma_GRP_V4,
               Sigma_GRP_custom,
               socure_synthetic_score_grp,
               Socure_EmailScore_GRP,
               Socure_PhoneScore_GRP,
               Socure_Name_DOB_SSN_Fail,
               Address_failure,
               Socure_watch_list_failure,
               Socure_FraudScore_fail,
               fraud_Score_decision_order_june2022,
               credit_locked,
               credit_frozen,
               application_status,
               account_offer_type,
               Threat_matrix_GRP,
               customer_risk_group_updated,
               Member_nonMember,
               name_phone_correlation_GRP,
               name_email_correlation_GRP,
               name_address_correlation_GRP,
               last_touch_channel_group,
               accountDefaultScore,
               firstPartyFraudScore,
               ewsCheck,
               money_campaign_ind,
               member_campaign_ind,
               Device_geo_Spoofing,
               applicant_group_socure_scores_v2,
               decision_waterfall_07122022,
               quarter_and_year,
               --IF_eligiblity,
               applicant_group_socure_reasoncode_v1,
               good_address_indicator,
               veriff_approved,
               funded_ind,
               ITIN_ind,
               "kyc_call_ind",
               "phone_risk_call_ind",
               "email_risk_call_ind",
               "address_risk_call_ind",
               simplified_decision_order_3_21,
               email_risk_reason_codes,
               phone_risk_reason_codes,
               ID_Theft_Indicator,
               business_user_id,
               referral_chain_velocity,
               avg_tenure_of_promoters_range) o
         LEFT OUTER JOIN TDM_RISK_MGMT_HUB.summarized.rr_dates ad ON o."appdate_id" = ad.date_id


-- select "appdate",
--        count(1) as apps
--
-- from final
-- where "appdate" >='2023-12-01'
-- group by 1