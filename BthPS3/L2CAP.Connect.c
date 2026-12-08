/**********************************************************************************
 *                                                                                *
 * BthPS3 - Windows kernel-mode Bluetooth profile and bus driver                  *
 *                                                                                *
 * BSD 3-Clause License                                                           *
 *                                                                                *
 * Copyright (c) 2018-2026, Nefarius Software Solutions e.U.                      *
 * All rights reserved.                                                           *
 *                                                                                *
 * Redistribution and use in source and binary forms, with or without             *
 * modification, are permitted provided that the following conditions are met:    *
 *                                                                                *
 * 1. Redistributions of source code must retain the above copyright notice, this *
 *    list of conditions and the following disclaimer.                            *
 *                                                                                *
 * 2. Redistributions in binary form must reproduce the above copyright notice,   *
 *    this list of conditions and the following disclaimer in the documentation   *
 *    and/or other materials provided with the distribution.                      *
 *                                                                                *
 * 3. Neither the name of the copyright holder nor the names of its               *
 *    contributors may be used to endorse or promote products derived from        *
 *    this software without specific prior written permission.                    *
 *                                                                                *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"    *
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE      *
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE *
 * DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE   *
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL     *
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR     *
 * SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER     *
 * CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,  *
 * OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE  *
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.           *
 *                                                                                *
 **********************************************************************************/


#include "Driver.h"
#include "L2CAP.Connect.tmh"
#include "BthPS3ETW.h"

#define REMOTE_NAME_RETRY_DELAY_MS 250

typedef struct _FILTER_CHANGE
{
    LIST_ENTRY Entry;
    BTH_ADDR Address;
    LIST_ENTRY Waiters;
} FILTER_CHANGE;

typedef struct _FILTER_WAITER
{
    LIST_ENTRY Entry;
    KEVENT Ready;
} FILTER_WAITER;

// Return with AdmissionLock held. Only a routing change for this address
// must finish before this request can look up or publish its PDO.
_IRQL_requires_(PASSIVE_LEVEL)
static VOID
AcquireAddressAdmission(PBTHPS3_SERVER_CONTEXT DevCtx, BTH_ADDR Address)
{
    PLIST_ENTRY head = &DevCtx->PendingFilterChanges;
retry:
    WdfWaitLockAcquire(DevCtx->AdmissionLock, NULL);
    for (PLIST_ENTRY entry = head->Flink; entry != head; entry = entry->Flink)
    {
        FILTER_CHANGE* change = CONTAINING_RECORD(entry, FILTER_CHANGE, Entry);
        if (change->Address == Address)
        {
            FILTER_WAITER waiter;
            KeInitializeEvent(&waiter.Ready, SynchronizationEvent, FALSE);
            InsertTailList(&change->Waiters, &waiter.Entry);
            WdfWaitLockRelease(DevCtx->AdmissionLock);
            // KernelMode keeps the stack-resident waiter available to the sender.
            KeWaitForSingleObject(&waiter.Ready, Executive, KernelMode, FALSE, NULL);
            // Another change may have started while this thread was waking.
            goto retry;
        }
    }
}

// Enter and return with AdmissionLock held. The stack record reserves this
// address across the synchronous filter call without pinning other addresses.
_IRQL_requires_(PASSIVE_LEVEL)
static NTSTATUS
DisableFilterForAddress(PBTHPS3_SERVER_CONTEXT DevCtx, BTH_ADDR Address)
{
    FILTER_CHANGE change;
    change.Address = Address;
    InitializeListHead(&change.Waiters);
    InsertTailList(&DevCtx->PendingFilterChanges, &change.Entry);
    WdfWaitLockRelease(DevCtx->AdmissionLock);

    NTSTATUS status = BthPS3PSM_DisablePatchSync(DevCtx->PsmFilter.IoTarget, 0);

    WdfWaitLockAcquire(DevCtx->AdmissionLock, NULL);
    RemoveEntryList(&change.Entry);
    while (!IsListEmpty(&change.Waiters))
    {
        PLIST_ENTRY entry = RemoveHeadList(&change.Waiters);
        FILTER_WAITER* waiter = CONTAINING_RECORD(entry, FILTER_WAITER, Entry);
        KeSetEvent(&waiter->Ready, IO_NO_INCREMENT, FALSE);
    }
    return status;
}

 //
 // Incoming connection request, prepare and send response
 // 
_IRQL_requires_max_(PASSIVE_LEVEL)
NTSTATUS
L2CAP_PS3_HandleRemoteConnect(
    _In_ PBTHPS3_SERVER_CONTEXT DevCtx,
    _In_ PINDICATION_PARAMETERS ConnectParams,
    _In_ BOOLEAN IsNameRetry
)
{
    NTSTATUS status = STATUS_UNSUCCESSFUL;
    struct _BRB_L2CA_OPEN_CHANNEL* brb = NULL;
    PFN_WDF_REQUEST_COMPLETION_ROUTINE completionRoutine = NULL;
    USHORT psm = ConnectParams->Parameters.Connect.Request.PSM;
    PBTHPS3_PDO_CONTEXT pPdoCtx = NULL;
    PBTHPS3_CLIENT_L2CAP_CHANNEL channel = NULL;
    WDFREQUEST brbAsyncRequest = NULL;
    CHAR remoteName[BTH_MAX_NAME_SIZE];
    DS_DEVICE_TYPE deviceType = DS_DEVICE_TYPE_UNKNOWN;
    BOOLEAN pdoRundownHeld = FALSE;
    BOOLEAN responseSent = FALSE;
    BOOLEAN registrationArmed = FALSE;


    FuncEntry(TRACE_L2CAP);

    //
    // First observable signal that a remote connection attempt reached the
    // profile driver at all; distinguishes "never arrived" from any later
    // rejection/failure for diagnostics.
    // 
    if (!IsNameRetry)
    {
        EventWriteRemoteConnectReceived(NULL, ConnectParams->BtAddress, psm);
    }

    // All passive and queued connects enter here. The retry delay takes place
    // before acquiring this lock. ClientsLock remains local to PDO operations.
    AcquireAddressAdmission(DevCtx, ConnectParams->BtAddress);

    //
    // Look for an existing connection object and reuse that
    // 
    status = BthPS3_PDO_RetrieveByBthAddr(
        DevCtx,
        ConnectParams->BtAddress,
        &pPdoCtx
    );

    NTSTATUS nameStatus = STATUS_NOT_FOUND;
    if (status == STATUS_NOT_FOUND)
    {
        WdfWaitLockRelease(DevCtx->AdmissionLock);
        RtlZeroMemory(remoteName, BTH_MAX_NAME_SIZE);
        nameStatus = BthPS3_GetDeviceName(DevCtx->Header.IoTarget, ConnectParams->BtAddress, remoteName);
        AcquireAddressAdmission(DevCtx, ConnectParams->BtAddress);
        // A successor may have published its PDO during the unlocked query.
        status = BthPS3_PDO_RetrieveByBthAddr(DevCtx, ConnectParams->BtAddress, &pPdoCtx);
    }

    if (NT_SUCCESS(status))
    {
        // A newer connection for this address won the race while this
        // initial Control request was deferred. Leave its channels intact.
        if (IsNameRetry)
        {
            BthPS3_PDO_RundownRelease(pPdoCtx);
            goto denyAdmission;
        }
        pdoRundownHeld = TRUE;
    }

    (void)BthPS3_SettingsContextInit(DevCtx);

    //
    // This device apparently isn't connected, allocate new object
    // 
    if (status == STATUS_NOT_FOUND)
    {
        if (NT_SUCCESS(nameStatus))
        {
            TraceInformation(
                TRACE_L2CAP,
                "Device %012llX name: %s",
                ConnectParams->BtAddress,
                remoteName
            );

            EventWriteRemoteDeviceName(NULL, ConnectParams->BtAddress, remoteName);

            // BTHport can publish the address before its HCI name request
            // completes. Defer this indication once, before accepting or
            // denying it. Return to BTHport so its name request can proceed.
            if (psm == PSM_DS3_HID_CONTROL && !IsNameRetry && remoteName[0] == '\0')
            {
                const ULONGLONG dueTime = KeQueryInterruptTime() +
                    WDF_ABS_TIMEOUT_IN_MS(REMOTE_NAME_RETRY_DELAY_MS);
                status = BthPS3_QueueRemoteConnect(DevCtx, ConnectParams, dueTime);
                if (NT_SUCCESS(status))
                {
                    WdfWaitLockRelease(DevCtx->AdmissionLock);
                    return STATUS_PENDING;
                }

                EventWriteRemoteConnectDispatchFailed(NULL, ConnectParams->BtAddress,
                    psm, KeGetCurrentIrql(), status);
                goto deviceIdentified; // Apply the usual unknown-device policy.
            }
        }
        else
        {
            TraceError(
                TRACE_L2CAP,
                "BthPS3_GetDeviceName failed with status %!STATUS!, dropping connection",
                nameStatus
            );

            EventWriteFailedWithNTStatus(NULL, __FUNCTION__, L"BthPS3_GetDeviceName", nameStatus);

            //
            // Name couldn't be resolved, drop connection
            // 
            goto denyAdmission;
        }

        //
        // Distinguish device type based on reported remote name
        // 

        //
        // Check if PLAYSTATION(R)3 Controller
        // 
        if (DevCtx->Settings.IsSIXAXISSupported
            && StringUtil_BthNameIsInCollection(remoteName, DevCtx->Settings.SIXAXISSupportedNames)) 
        {
            deviceType = DS_DEVICE_TYPE_SIXAXIS;

            TraceInformation(
                TRACE_L2CAP,
                "Device %012llX identified as SIXAXIS compatible",
                ConnectParams->BtAddress
            );

            EventWriteRemoteDeviceIdentified(NULL, ConnectParams->BtAddress, L"SIXAXIS");

            goto deviceIdentified;
        }

        //
        // Check if Navigation Controller
        // 
        if (DevCtx->Settings.IsNAVIGATIONSupported
            && StringUtil_BthNameIsInCollection(remoteName, DevCtx->Settings.NAVIGATIONSupportedNames)) 
        {
            deviceType = DS_DEVICE_TYPE_NAVIGATION;

            TraceInformation(
                TRACE_L2CAP,
                "Device %012llX identified as NAVIGATION compatible",
                ConnectParams->BtAddress
            );

            EventWriteRemoteDeviceIdentified(NULL, ConnectParams->BtAddress, L"NAVIGATION");

            goto deviceIdentified;
        }

        //
        // Check if Motion Controller
        // 
        if (DevCtx->Settings.IsMOTIONSupported
            && StringUtil_BthNameIsInCollection(remoteName, DevCtx->Settings.MOTIONSupportedNames)) 
        {
            deviceType = DS_DEVICE_TYPE_MOTION;

            TraceInformation(
                TRACE_L2CAP,
                "Device %012llX identified as MOTION compatible",
                ConnectParams->BtAddress
            );

            EventWriteRemoteDeviceIdentified(NULL, ConnectParams->BtAddress, L"MOTION");

            goto deviceIdentified;
        }

        //
        // Check if Wireless Controller
        // 
        if (DevCtx->Settings.IsWIRELESSSupported
            && StringUtil_BthNameIsInCollection(remoteName, DevCtx->Settings.WIRELESSSupportedNames))
        {
            deviceType = DS_DEVICE_TYPE_WIRELESS;

            TraceInformation(
                TRACE_L2CAP,
                "Device %012llX identified as WIRELESS compatible",
                ConnectParams->BtAddress
            );

            EventWriteRemoteDeviceIdentified(NULL, ConnectParams->BtAddress, L"WIRELESS");

            goto deviceIdentified;
        }

    deviceIdentified:

        //
        // We were not able to identify, drop it
        // 
        if (deviceType == DS_DEVICE_TYPE_UNKNOWN)
        {
            TraceEvents(TRACE_LEVEL_WARNING,
                TRACE_L2CAP,
                "Device %012llX not identified or denied, dropping connection",
                ConnectParams->BtAddress
            );

            EventWriteRemoteDeviceNotIdentified(NULL, ConnectParams->BtAddress);

            //
            // Filter re-routed potentially unsupported device, disable
            // 
            if (DevCtx->Settings.AutoDisableFilter)
            {
                const ULONG autoEnable = DevCtx->Settings.AutoEnableFilter;
                const ULONG delay = DevCtx->Settings.AutoEnableFilterDelay;
                if (!NT_SUCCESS(status = DisableFilterForAddress(DevCtx, ConnectParams->BtAddress)))
                {
                    TraceError(
                        TRACE_L2CAP,
                        "BthPS3PSM_DisablePatchSync failed with status %!STATUS!",
                        status
                    );
                }
                else
                {
                    TraceInformation(
                        TRACE_L2CAP,
                        "Filter disabled"
                    );

                    EventWriteAutoDisableFilter(NULL);

                    //
                    // Fire off re-enable timer
                    // 
                    if (autoEnable)
                    {
                        TraceInformation(
                            TRACE_L2CAP,
                            "Filter disabled, re-enabling in %d seconds",
                            delay
                        );

                        EventWriteAutoEnableFilter(NULL, delay);

                        (void)WdfTimerStart(
                            DevCtx->PsmFilter.AutoResetTimer,
                            WDF_REL_TIMEOUT_IN_SEC(delay)
                        );
                    }
                }
            }

            //
            // Unsupported device, drop connection
            // 
            goto denyAdmission;
        }

        //
        // Allocate new connection object
        // 
        if (!NT_SUCCESS(status = BthPS3_PDO_Create(
            DevCtx,
            ConnectParams->BtAddress,
            deviceType,
            remoteName,
            &pPdoCtx
        )))
        {
            TraceError(
                TRACE_L2CAP,
                "ClientConnections_CreateAndInsert failed with status %!STATUS!", 
                status
            );
            goto admissionFailed;
        }

        pdoRundownHeld = TRUE;
    }

    if (pPdoCtx == NULL)
    {
        status = STATUS_INSUFFICIENT_RESOURCES;
        goto admissionFailed;
    }

    //
    // Adjust control flow depending on PSM
    // 
    switch (psm)
    {
    case PSM_DS3_HID_CONTROL:
        completionRoutine = L2CAP_PS3_ControlConnectResponseCompleted;
        channel = &pPdoCtx->HidControlChannel;
        break;
    case PSM_DS3_HID_INTERRUPT:
        completionRoutine = L2CAP_PS3_InterruptConnectResponseCompleted;
        channel = &pPdoCtx->HidInterruptChannel;
        break;
    default:
        status = STATUS_INVALID_PARAMETER;
        goto admissionFailed;
    }

    // Reserve this channel before touching its reusable request or BRB.
    // A competing Control indication can arrive after a retry has published its PDO.
    if (channel->CallbackContext != NULL &&
        InterlockedCompareExchange(&channel->CallbackContext->BthportOwnsRegistration, 0, 0) != 0)
    {
        BthPS3_PDO_RundownRelease(pPdoCtx);
        goto denyAdmission;
    }

    if (channel->CallbackContext == NULL ||
        !BthPS3_L2CAP_CallbackContextArmRegistration(channel->CallbackContext))
    {
        status = STATUS_INVALID_DEVICE_STATE;
        goto admissionFailed;
    }
    registrationArmed = TRUE;
    WdfWaitLockRelease(DevCtx->AdmissionLock);

    channel->ChannelHandle = ConnectParams->ConnectionHandle;
    brbAsyncRequest = channel->ConnectDisconnectRequest;
    brb = (struct _BRB_L2CA_OPEN_CHANNEL*)&(channel->ConnectDisconnectBrb);

    CLIENT_CONNECTION_REQUEST_REUSE(brbAsyncRequest);
    DevCtx->Header.ProfileDrvInterface.BthReuseBrb((PBRB)brb, BRB_L2CA_OPEN_CHANNEL_RESPONSE);

    //
    // Pass connection object along as context
    // 
    brb->Hdr.ClientContext[0] = pPdoCtx;

    brb->BtAddress = ConnectParams->BtAddress;
    brb->Psm = psm;
    brb->ChannelHandle = ConnectParams->ConnectionHandle;
    brb->Response = CONNECT_RSP_RESULT_SUCCESS;

    brb->ChannelFlags = CF_ROLE_EITHER;

    brb->ConfigOut.Flags = 0;
    brb->ConfigIn.Flags = 0;

    //
    // Set expected and preferred MTU to max value
    // 
    brb->ConfigOut.Flags |= CFG_MTU;
    brb->ConfigOut.Mtu.Max = L2CAP_MAX_MTU;
    brb->ConfigOut.Mtu.Min = L2CAP_MIN_MTU;
    brb->ConfigOut.Mtu.Preferred = L2CAP_MAX_MTU;

    brb->ConfigIn.Flags = CFG_MTU;
    brb->ConfigIn.Mtu.Max = brb->ConfigOut.Mtu.Max;
    brb->ConfigIn.Mtu.Min = brb->ConfigOut.Mtu.Min;
    brb->ConfigIn.Mtu.Preferred = brb->ConfigOut.Mtu.Preferred;

    //
    // Remaining L2CAP defaults
    // 
    brb->ConfigOut.FlushTO.Max = L2CAP_DEFAULT_FLUSHTO;
    brb->ConfigOut.FlushTO.Min = L2CAP_MIN_FLUSHTO;
    brb->ConfigOut.FlushTO.Preferred = L2CAP_DEFAULT_FLUSHTO;
    brb->ConfigOut.ExtraOptions = 0;
    brb->ConfigOut.NumExtraOptions = 0;
    brb->ConfigOut.LinkTO = 0;

    //
    // Max count of MTUs to stay buffered until discarded
    // 
    brb->IncomingQueueDepth = 10;

    //
    // Get notifications about disconnect and QOS. CallbackContext is the
    // per-channel allocation that outlives the PDO; ReferenceObject is the
    // long-lived server FDO so BTHport does not pin the child PDO.
    //
    brb->CallbackFlags = CALLBACK_DISCONNECT | CALLBACK_CONFIG_QOS;
    brb->Callback = &L2CAP_PS3_ConnectionIndicationCallback;
    brb->CallbackContext = channel->CallbackContext;
    brb->ReferenceObject = (PVOID)WdfDeviceWdmGetDeviceObject(DevCtx->Header.Device);

    if (!NT_SUCCESS(status = BthPS3_PDO_RundownAcquire(pPdoCtx)))
    {
        TraceError(
            TRACE_L2CAP,
            "BthPS3_PDO_RundownAcquire failed with status %!STATUS!",
            status
        );
        goto exit;
    }

    WdfSpinLockAcquire(channel->ConnectionStateLock);
    channel->ConnectionState = ConnectionStateConnecting;
    KeClearEvent(&channel->DisconnectEvent);
    WdfSpinLockRelease(channel->ConnectionStateLock);

    //
    // Submit response
    // 
    if (!NT_SUCCESS(status = BthPS3_SendBrbAsync(
        DevCtx->Header.IoTarget,
        brbAsyncRequest,
        (PBRB)brb,
        sizeof(*brb),
        completionRoutine,
        brb
    )))
    {
        TraceError(
            TRACE_L2CAP,
            "BthPS3_SendBrbAsync failed with status %!STATUS!",
            status
        );

        WdfSpinLockAcquire(channel->ConnectionStateLock);
        channel->ConnectionState = ConnectionStateConnectFailed;
        KeSetEvent(&channel->DisconnectEvent, 0, FALSE);
        WdfSpinLockRelease(channel->ConnectionStateLock);

        BthPS3_L2CAP_CallbackContextReleaseRegistration(channel->CallbackContext);
        registrationArmed = FALSE;
        BthPS3_PDO_RundownRelease(pPdoCtx);
    }
    else
    {
        responseSent = TRUE;
    }

exit:

    if (!NT_SUCCESS(status) && registrationArmed && channel != NULL)
    {
        BthPS3_L2CAP_CallbackContextReleaseRegistration(channel->CallbackContext);
        registrationArmed = FALSE;
    }

    if (!NT_SUCCESS(status) && pPdoCtx != NULL)
    {
        BthPS3_PDO_Destroy(&DevCtx->Header, pPdoCtx);
    }

    if (pdoRundownHeld && pPdoCtx != NULL)
    {
        BthPS3_PDO_RundownRelease(pPdoCtx);
        pdoRundownHeld = FALSE;
    }

    //
    // Every IndicationRemoteConnect must receive exactly one OPEN
    // response. Early deny paths return before this label; any other
    // failure must still reject the remote so the stack does not stall.
    //
    if (!NT_SUCCESS(status) && !responseSent)
    {
        (void)L2CAP_PS3_DenyRemoteConnect(DevCtx, ConnectParams);
        responseSent = TRUE;
        EventWriteL2CAPRemoteConnectFailed(NULL, psm, status);
    }

    FuncExit(TRACE_L2CAP, "status=%!STATUS!", status);

    return status;

denyAdmission:
    WdfWaitLockRelease(DevCtx->AdmissionLock);
    return L2CAP_PS3_DenyRemoteConnect(DevCtx, ConnectParams);

admissionFailed:
    WdfWaitLockRelease(DevCtx->AdmissionLock);
    goto exit;
}
