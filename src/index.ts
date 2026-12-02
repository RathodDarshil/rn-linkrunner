import { NativeModules, Platform } from 'react-native';
import type {
  AttributionData,
  DeeplinkData,
  IntegrationData,
  LinkrunnerConsent,
  UserData,
} from './types';
import packageJson from '../package.json';

const LINKING_ERROR =
  `The package 'rn-linkrunner' doesn't seem to be linked. Make sure: \n\n` +
  Platform.select({ ios: "- You have run 'pod install'\n", default: '' }) +
  '- You rebuilt the app after installing the package\n' +
  '- You are not using Expo Go\n';

const LinkrunnerSDKModule = NativeModules.LinkrunnerSDK;

if (!LinkrunnerSDKModule) {
  throw new Error(LINKING_ERROR);
}

const packageVersion = packageJson.version;

class Linkrunner {
  private token: string | null;

  constructor() {
    this.token = null;
  }

  getPackageVersion() {
    return packageVersion;
  }

  /**
   * Initializes the SDK. Call it once on app start.
   *
   * @param privacyMode `true` stops collection of every device-level identifier
   * (GAID, App Set ID, Android ID, IDFA, IDFV and similar) and never shows the ATT
   * prompt. Use it for apps directed at children. The native SDK stores the value:
   * `true` stays on across launches until you call `init` with `false`. Leave it
   * out to keep the stored value. Default off.
   */
  async init(
    token: string,
    secretKey?: string,
    keyId?: string,
    disableIdfa?: boolean,
    debug: boolean = false,
    privacyMode?: boolean
  ) {
    if (!token) {
      console.error('Linkrunner needs your project token to initialize!');
      return;
    }

    this.token = token;

    // Unset must reach native as null, never false: false would turn a stored `true` off.
    const privacyModeValue =
      typeof privacyMode === 'boolean' ? privacyMode : null;

    try {
      let result;
      if (Platform.OS === 'android') {
        result = await LinkrunnerSDKModule.init(token, {
          secretKey,
          keyId,
          debug,
          packageVersion,
          privacyMode: privacyModeValue,
        });
      } else {
        // iOS init maintains backwards compatibility
        result = await LinkrunnerSDKModule.initializeSDK({
          token: token,
          secretKey,
          keyId,
          disableIdfa,
          debug,
          privacyMode: privacyModeValue,
        });
      }

      if (__DEV__) {
        console.log('Init successful');
        console.log('Linkrunner initialised successfully');
        console.log('init response > ', result);
      }

      return;
    } catch (error) {
      console.error('Error initializing linkrunner via native module', error);
      throw error;
    }
  }

  async signup({
    data,
    user_data,
  }: {
    data?: { [key: string]: any };
    user_data: UserData & { id: string };
  }) {
    if (!this.token) {
      console.error('Linkrunner: Signup failed, token not initialized');
      return;
    }

    // Validate user_data has required id field
    if (!user_data || !user_data.id) {
      console.error('Linkrunner: User data with id is required');
      return;
    }

    try {
      // Pass null as data if it's undefined to avoid potential issues
      const result = await LinkrunnerSDKModule.signup(user_data, data || {});

      if (__DEV__) {
        console.log('Linkrunner signup successful');
        console.log('signup response > ', result);
      }

      return;
    } catch (error) {
      console.error('Error during signup via native module', error);
      throw error;
    }
  }

  /**
   * Sets user data for this install. Can be called right after `init`: `id` is
   * optional, so you can pass only analytics ids (Mixpanel, Amplitude, PostHog, ...)
   * before your app knows the user. Linkrunner then sets its attribution properties
   * on those tools' profiles.
   */
  async setUserData(user_data: UserData) {
    if (!this.token) {
      console.error('Linkrunner: Set user data failed, token not initialized');
      return;
    }

    try {
      const result = await LinkrunnerSDKModule.setUserData(user_data);

      if (__DEV__) {
        console.log('Linkrunner user data set successfully');
        console.log('set user data response > ', result);
      }

      return result;
    } catch (error) {
      console.error('Error setting user data via native module', error);
      throw error;
    }
  }

  /** @deprecated Use trackEvent(eventName, { amount, paymentId, currency, userId }) instead. */
  async capturePayment({
    amount,
    userId,
    paymentId,
    type,
    status,
    eventData,
  }: {
    paymentId: string;
    userId: string;
    amount: number;
    type?:
      | 'FIRST_PAYMENT'
      | 'WALLET_TOPUP'
      | 'FUNDS_WITHDRAWAL'
      | 'SUBSCRIPTION_CREATED'
      | 'SUBSCRIPTION_RENEWED'
      | 'DEFAULT'
      | 'ONE_TIME'
      | 'RECURRING';
    status?:
      | 'PAYMENT_INITIATED'
      | 'PAYMENT_COMPLETED'
      | 'PAYMENT_FAILED'
      | 'PAYMENT_CANCELLED';
    eventData?: Record<string, any>;
  }) {
    if (!this.token) {
      console.error(
        'Linkrunner: Payment capture failed, token not initialized'
      );
      return;
    }

    if (!paymentId || paymentId.trim().length === 0) {
      const error = new Error(
        'Linkrunner: paymentId is required to capture a payment'
      );
      console.error(error.message);
      throw error;
    }

    try {
      const paymentData = {
        paymentId,
        userId,
        amount,
        type: type || 'DEFAULT',
        status: status || 'PAYMENT_COMPLETED',
        eventData: eventData,
      };

      const result = await LinkrunnerSDKModule.capturePayment(paymentData);

      if (__DEV__) {
        console.log('Linkrunner payment captured successfully');
        console.log('capture payment response > ', result);
      }
    } catch (error) {
      console.error('Error capturing payment via native module', error);
      throw error;
    }
  }

  /** @deprecated Send the same paymentId with status PAYMENT_CANCELLED through trackEvent instead. */
  async removePayment({
    userId,
    paymentId,
  }: {
    paymentId?: string;
    userId: string;
  }) {
    if (!this.token) {
      console.error(
        'Linkrunner: Payment removal failed, token not initialized'
      );
      return;
    }

    try {
      const paymentData = {
        paymentId: paymentId || '',
        userId,
      };

      const result = await LinkrunnerSDKModule.removePayment(paymentData);

      if (__DEV__) {
        console.log('Linkrunner payment removed successfully');
        console.log('remove payment response > ', result);
      }
    } catch (error) {
      console.error('Error removing payment via native module', error);
      throw error;
    }
  }

  /** Track an in-app event; it is a payment when eventData has amount, paymentId and currency (plus userId and optional status). */
  async trackEvent(
    eventName: string,
    eventData?: Record<string, any>,
    eventId?: string | number
  ) {
    let finalEventId: string | null = null;

    if (eventId != null) {
      if (typeof eventId === 'string' || typeof eventId === 'number') {
        finalEventId = String(eventId);
      } else {
        console.warn(
          'Linkrunner: eventId must be a string or number. Received:',
          typeof eventId,
          '. Ignoring eventId.'
        );
        finalEventId = null;
      }
    }

    if (!this.token) {
      console.error('Linkrunner: Track event failed, token not initialized');
      return;
    }

    if (!eventName) {
      return console.error('Linkrunner: Event name is required');
    }

    try {
      const result = await LinkrunnerSDKModule.trackEvent(
        eventName,
        eventData || {},
        finalEventId
      );

      if (__DEV__) {
        console.log('Linkrunner event tracked successfully:', eventName);
        console.log('track event response > ', result);
      }

      return result?.data;
    } catch (error) {
      console.error('Error tracking event via native module', error);
      throw error;
    }
  }
  async setAdditionalData(
    integrationData: IntegrationData
  ): Promise<void | any> {
    if (!this.token) {
      console.error(
        'Linkrunner: Setting integration data failed, token not initialized'
      );
      return;
    }

    if (!integrationData || Object.keys(integrationData).length === 0) {
      console.error('Linkrunner: Integration data is required');
      return;
    }

    try {
      // Call the native module implementation
      const result = await LinkrunnerSDKModule.setAdditionalData(
        integrationData
      );

      if (__DEV__) {
        console.log(
          'Linkrunner: Integration data set successfully',
          integrationData
        );
        console.log('set additional data response > ', result);
      }

      return result?.data;
    } catch (error) {
      console.error('Linkrunner: Setting integration data failed');
      console.error('Linkrunner: ', error);
      throw error;
    }
  }

  async getAttributionData(): Promise<AttributionData | void> {
    if (!this.token) {
      console.error(
        'Linkrunner: Getting attribution data failed, token not initialized'
      );
      return;
    }

    try {
      const result = await LinkrunnerSDKModule.getAttributionData();

      if (__DEV__) {
        console.log('Linkrunner: Attribution data retrieved successfully');
        console.log('get attribution data response > ', result);
      }

      return result as AttributionData;
    } catch (error) {
      console.error('Linkrunner: Getting attribution data failed');
      console.error('Linkrunner: ', error);
      throw error;
    }
  }

  enablePIIHashing(enabled: boolean = true): void {
    try {
      LinkrunnerSDKModule.enablePIIHashing(enabled);

      if (__DEV__) {
        console.log(
          `Linkrunner: PII hashing ${enabled ? 'enabled' : 'disabled'}`
        );
      }
    } catch (error) {
      console.error(
        `Linkrunner: Failed to ${enabled ? 'enable' : 'disable'} PII hashing`
      );
      console.error('Linkrunner: ', error);
    }
  }

  /**
   * Attribute this install to a preload partner campaign, for apps preinstalled on
   * devices by a phone maker or carrier. Call it before `init`. A blank campaign is
   * ignored. Android only: on iOS this does nothing.
   *
   * @example
   * linkrunner.setPreinstallAttribution('oem_campaign', 'partner_id', 'site_id');
   */
  setPreinstallAttribution(
    campaign: string,
    partner?: string,
    siteId?: string
  ): void {
    try {
      if (Platform.OS !== 'android') {
        return;
      }

      // Native takes a non-null campaign string; anything else would fail in the bridge.
      if (typeof campaign !== 'string') {
        console.warn(
          'Linkrunner: setPreinstallAttribution ignored, campaign must be a string'
        );
        return;
      }

      LinkrunnerSDKModule.setPreinstallAttribution(
        campaign,
        partner ?? null,
        siteId ?? null
      );

      if (__DEV__) {
        console.log('Linkrunner: Preinstall attribution set', {
          campaign,
          partner,
          siteId,
        });
      }
    } catch (error) {
      console.error('Linkrunner: Failed to set preinstall attribution');
      console.error('Linkrunner: ', error);
    }
  }

  /**
   * Set the Google Ads consent state.
   *
   * Call it before `init` so the first payload carries the correct state, and call it
   * again whenever your CMP state changes. The values replace the previous ones and are
   * persisted, so a returning user keeps their state without you re-supplying it.
   *
   * Anything omitted or left 'unknown' is reported as unknown rather than assumed
   * granted, and is dropped from the payload entirely.
   *
   * Required only if you run Google App Campaigns and have users in the EEA, the UK,
   * or Switzerland. Supported on iOS and Android.
   *
   * @example
   * linkrunner.setConsent({
   *   isEEA: 'granted',
   *   hasConsentForDataUsage: 'granted',
   *   hasConsentForAdsPersonalization: 'denied',
   * });
   */
  setConsent(consent: LinkrunnerConsent): void {
    try {
      if (Platform.OS !== 'ios' && Platform.OS !== 'android') {
        return;
      }

      LinkrunnerSDKModule.setConsent({
        isEEA: consent.isEEA ?? 'unknown',
        hasConsentForDataUsage: consent.hasConsentForDataUsage ?? 'unknown',
        hasConsentForAdsPersonalization:
          consent.hasConsentForAdsPersonalization ?? 'unknown',
      });

      if (__DEV__) {
        console.log('Linkrunner: Consent set', consent);
      }
    } catch (error) {
      console.error('Linkrunner: Failed to set consent');
      console.error('Linkrunner: ', error);
    }
  }

  /**
   * Collect Google Ads consent automatically from an IAB TCF v2.2/v2.3 Consent
   * Management Platform.
   *
   * When enabled, the SDK reads the CMP's standard `IABTCF_*` keys. Anything set
   * explicitly through `setConsent` still wins, per signal.
   *
   * Opt in rather than automatic, because interpreting a TC string on your behalf is a
   * legal judgement. Only enable it if you use a TCF-compliant CMP: custom consent
   * screens and Firebase Consent Mode do not write those keys. Not persisted, so call
   * it on every launch before `init`. iOS only.
   */
  enableTCFConsentCollection(enabled: boolean = true): void {
    try {
      if (Platform.OS !== 'ios') {
        return;
      }

      LinkrunnerSDKModule.enableTCFConsentCollection(enabled);

      if (__DEV__) {
        console.log(
          `Linkrunner: TCF consent collection ${
            enabled ? 'enabled' : 'disabled'
          }`
        );
      }
    } catch (error) {
      console.error(
        `Linkrunner: Failed to ${
          enabled ? 'enable' : 'disable'
        } TCF consent collection`
      );
      console.error('Linkrunner: ', error);
    }
  }

  async setPushToken(pushToken: string): Promise<void> {
    if (!this.token) {
      console.error(
        'Linkrunner: Setting push token failed, token not initialized'
      );
      return;
    }

    if (!pushToken || pushToken.trim().length === 0) {
      throw new Error('Push token cannot be empty');
    }

    try {
      await LinkrunnerSDKModule.setPushToken(pushToken);

      if (__DEV__) {
        console.log('Linkrunner: Push token set successfully');
      }
    } catch (error) {
      console.error('Linkrunner: Failed to set push token:', error);
      throw error;
    }
  }

  async setCustomerUserId(userId: string): Promise<void> {
    if (!this.token) {
      console.error(
        'Linkrunner: Setting customer user ID failed, token not initialized'
      );
      return;
    }

    if (!userId || userId.trim().length === 0) {
      throw new Error('Customer user ID cannot be empty');
    }

    try {
      await LinkrunnerSDKModule.setCustomerUserId(userId);

      if (__DEV__) {
        console.log('Linkrunner: Customer user ID set successfully');
      }
    } catch (error) {
      console.error('Linkrunner: Failed to set customer user ID:', error);
      throw error;
    }
  }

  async handleDeeplink(
    deeplinkUrl: string | null
  ): Promise<DeeplinkData | void> {
    if (!deeplinkUrl || deeplinkUrl.trim().length === 0) {
      if (__DEV__) {
        console.log(
          'Linkrunner: handleDeeplink called with null or empty URL, ignoring'
        );
      }
      return;
    }

    if (!this.token) {
      console.error('Linkrunner: handleDeeplink failed, token not initialized');
      return;
    }

    try {
      const result = await LinkrunnerSDKModule.handleDeeplink(deeplinkUrl);

      if (__DEV__) {
        console.log(
          'Linkrunner: handleDeeplink successful for URL:',
          deeplinkUrl
        );
        console.log('handleDeeplink response > ', result);
      }

      return result as DeeplinkData;
    } catch (error) {
      console.error('Linkrunner: handleDeeplink failed:', error);
      throw error;
    }
  }
}

const linkrunner = new Linkrunner();

export type {
  AttributionData,
  CampaignData,
  ConsentStatus,
  DeeplinkData,
  IntegrationData,
  LinkrunnerConsent,
  UserData,
} from './types';

export { PaymentStatus } from './types';

export default linkrunner;
